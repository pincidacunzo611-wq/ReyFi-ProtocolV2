// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IFeeCollector.sol";
import "../interfaces/IVeREY.sol";

/// @title FeeCollector - 手续费收集与分配
/// @notice 统一手续费收集入口，按比例分配给 veREY 持有者、安全基金和协议金库
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 分配规则（默认，可通过 DAO 治理调整）:
///   50% → veREY 持有者分红 (基于 veREY 权重)
///   10% → 安全基金 (用于坏账覆盖、紧急储备)
///   40% → 协议金库 (DAO 管理)
///
/// 分红机制:
///   采用 "每单位分红累加器" (Dividend Per Share) 模式
///   - 每次收取手续费时，veREY 份额的分红累加 accDividendsPerVeREY
///   - 用户 claim 时，计算 (当前累积 - 上次已结算) × veREY余额
///   - 高效 O(1) 的分红分配，无需遍历所有持有者
///
/// 手续费来源 (Phase 2+):
///   - ReySwap: 0.05% 交易手续费
///   - ReyLend: 借贷利差
///   - ReyFutures: 期货交易手续费 + 清算罚金
///   - ReyOptions: 期权交易手续费
///   - ReyBonds: 债券发行费
contract FeeCollector is IFeeCollector, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    /// @notice 累加器精度
    uint256 public constant PRECISION = 1e18;

    // ============ 状态变量 ============

    /// @notice veREY 合约引用（用于查询持有者权重）
    IVeREY public veREY;

    /// @notice 安全基金地址
    address public safetyFund;

    /// @notice 协议金库地址（DAO 管理）
    address public treasury;

    // --- 分配比例（基点, 总计 10000）---

    /// @notice veREY 持有者分红比例 (默认 5000 = 50%)
    uint256 public veREYShare;

    /// @notice 安全基金比例 (默认 1000 = 10%)
    uint256 public safetyFundShare;

    /// @notice 协议金库比例 (默认 4000 = 40%)
    uint256 public treasuryShare;

    // --- 手续费统计 ---

    /// @notice 每种代币的总收取量: token → 累计总量
    mapping(address => uint256) public totalCollected;

    // --- 分红追踪 ---

    /// @notice 每单位 veREY 累积分红: token → 累积值 (scaled by PRECISION)
    mapping(address => uint256) public accDividendsPerVeREY;

    /// @notice 用户已结算的分红点: user → token → 已结算的 accDividendsPerVeREY
    mapping(address => mapping(address => uint256)) public userDividendDebt;

    /// @notice 用户已计算但未提取的分红: user → token → 待提取数量
    mapping(address => mapping(address => uint256)) public pendingDividends;

    // --- 代币注册 ---

    /// @notice 所有已注册的手续费代币列表
    address[] public feeTokens;

    /// @notice 代币是否已注册: token → bool
    mapping(address => bool) public isFeeToken;

    // --- 权限控制 ---

    /// @notice 已授权的手续费来源（协议模块）: source → bool
    mapping(address => bool) public authorizedSources;

    // ============ 事件 ============

    event FeeCollected(address indexed token, uint256 amount, string source);
    event DividendsDistributed(
        address indexed token,
        uint256 veREYAmount,
        uint256 safetyAmount,
        uint256 treasuryAmount
    );
    event DividendsClaimed(address indexed user, address indexed token, uint256 amount);
    event DistributionUpdated(uint256 veREYShare, uint256 safetyFundShare, uint256 treasuryShare);
    event SourceAuthorized(address indexed source);
    event SourceRevoked(address indexed source);
    event SafetyFundUpdated(address indexed oldFund, address indexed newFund);
    event TreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);

    // ============ 升级预留存储空间 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化合约
    /// @param _veREY      veREY 合约地址
    /// @param _safetyFund 安全基金地址
    /// @param _treasury   协议金库地址
    /// @param _owner      合约所有者（后续应转为 TimeLock）
    function initialize(
        address _veREY,
        address _safetyFund,
        address _treasury,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(_veREY != address(0), "FeeCollector: invalid veREY address");
        require(_safetyFund != address(0), "FeeCollector: invalid safety fund address");
        require(_treasury != address(0), "FeeCollector: invalid treasury address");

        veREY = IVeREY(_veREY);
        safetyFund = _safetyFund;
        treasury = _treasury;

        // 默认分配比例: 50% veREY, 10% 安全基金, 40% 金库
        veREYShare = 5000;
        safetyFundShare = 1000;
        treasuryShare = 4000;
    }

    // ============ 手续费收集 ============

    /// @inheritdoc IFeeCollector
    /// @dev 调用方需先 approve 本合约，然后调用此函数
    ///      仅授权的协议模块或 owner 可调用
    function collectFee(
        address token,
        uint256 amount,
        string calldata source
    ) external override nonReentrant {
        require(
            authorizedSources[msg.sender] || msg.sender == owner(),
            "FeeCollector: unauthorized source"
        );
        require(amount > 0, "FeeCollector: amount must be > 0");

        // 转入手续费代币
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);

        // 首次出现的代币自动注册
        if (!isFeeToken[token]) {
            feeTokens.push(token);
            isFeeToken[token] = true;
        }

        totalCollected[token] += amount;

        // 按比例分配
        _distribute(token, amount);

        emit FeeCollected(token, amount, source);
    }

    // ============ 分配逻辑 ============

    /// @dev 按设定比例分配手续费:
    ///      1. 安全基金份额 → 直接转账
    ///      2. 金库份额 → 直接转账
    ///      3. veREY 份额 → 累加到分红累加器
    function _distribute(address token, uint256 amount) internal {
        uint256 veREYAmount = (amount * veREYShare) / 10000;
        uint256 safetyAmount = (amount * safetyFundShare) / 10000;
        // 剩余给金库（避免精度丢失）
        uint256 treasuryAmount = amount - veREYAmount - safetyAmount;

        // 安全基金: 直接转账
        if (safetyAmount > 0) {
            IERC20(token).safeTransfer(safetyFund, safetyAmount);
        }

        // 协议金库: 直接转账
        if (treasuryAmount > 0) {
            IERC20(token).safeTransfer(treasury, treasuryAmount);
        }

        // veREY 分红: 更新累加器
        if (veREYAmount > 0) {
            uint256 totalVeREY = veREY.totalSupply();
            if (totalVeREY > 0) {
                accDividendsPerVeREY[token] += (veREYAmount * PRECISION) / totalVeREY;
            } else {
                // 无 veREY 持有者时，回退到金库
                IERC20(token).safeTransfer(treasury, veREYAmount);
            }
        }

        emit DividendsDistributed(token, veREYAmount, safetyAmount, treasuryAmount);
    }

    // ============ 分红提取 ============

    /// @inheritdoc IFeeCollector
    function claimDividends(address token) external override nonReentrant returns (uint256) {
        _updatePendingDividends(msg.sender, token);

        uint256 claimable = pendingDividends[msg.sender][token];
        if (claimable > 0) {
            pendingDividends[msg.sender][token] = 0;
            IERC20(token).safeTransfer(msg.sender, claimable);
            emit DividendsClaimed(msg.sender, token, claimable);
        }

        return claimable;
    }

    /// @notice 一次性提取所有代币的分红
    function claimAllDividends() external nonReentrant {
        uint256 length = feeTokens.length;
        for (uint256 i = 0; i < length; i++) {
            address token = feeTokens[i];
            _updatePendingDividends(msg.sender, token);

            uint256 claimable = pendingDividends[msg.sender][token];
            if (claimable > 0) {
                pendingDividends[msg.sender][token] = 0;
                IERC20(token).safeTransfer(msg.sender, claimable);
                emit DividendsClaimed(msg.sender, token, claimable);
            }
        }
    }

    /// @dev 更新用户的待领取分红
    ///      公式: newDividends = veREYBalance × (accPerVeREY - userDebt) / PRECISION
    function _updatePendingDividends(address user, address token) internal {
        uint256 veREYBalance = veREY.balanceOf(user);
        uint256 accPerVeREY = accDividendsPerVeREY[token];
        uint256 debt = userDividendDebt[user][token];

        if (veREYBalance > 0 && accPerVeREY > debt) {
            uint256 newDividends = (veREYBalance * (accPerVeREY - debt)) / PRECISION;
            pendingDividends[user][token] += newDividends;
        }

        userDividendDebt[user][token] = accPerVeREY;
    }

    // ============ 查询操作 ============

    /// @inheritdoc IFeeCollector
    function getClaimable(address user, address token) external view override returns (uint256) {
        uint256 veREYBalance = veREY.balanceOf(user);
        uint256 accPerVeREY = accDividendsPerVeREY[token];
        uint256 debt = userDividendDebt[user][token];

        uint256 pending = pendingDividends[user][token];
        if (veREYBalance > 0 && accPerVeREY > debt) {
            pending += (veREYBalance * (accPerVeREY - debt)) / PRECISION;
        }

        return pending;
    }

    /// @notice 获取所有手续费代币列表
    function getFeeTokens() external view returns (address[] memory) {
        return feeTokens;
    }

    /// @notice 获取手续费代币数量
    function feeTokenCount() external view returns (uint256) {
        return feeTokens.length;
    }

    // ============ 管理操作 ============

    /// @notice 调整分配比例（需通过 DAO 治理）
    /// @param _veREYShare      veREY 分红比例（基点）
    /// @param _safetyFundShare 安全基金比例（基点）
    /// @param _treasuryShare   协议金库比例（基点）
    function setDistribution(
        uint256 _veREYShare,
        uint256 _safetyFundShare,
        uint256 _treasuryShare
    ) external onlyOwner {
        require(
            _veREYShare + _safetyFundShare + _treasuryShare == 10000,
            "FeeCollector: shares must sum to 10000"
        );

        veREYShare = _veREYShare;
        safetyFundShare = _safetyFundShare;
        treasuryShare = _treasuryShare;

        emit DistributionUpdated(_veREYShare, _safetyFundShare, _treasuryShare);
    }

    /// @notice 更新安全基金地址
    function setSafetyFund(address _safetyFund) external onlyOwner {
        require(_safetyFund != address(0), "FeeCollector: invalid address");
        address oldFund = safetyFund;
        safetyFund = _safetyFund;
        emit SafetyFundUpdated(oldFund, _safetyFund);
    }

    /// @notice 更新协议金库地址
    function setTreasury(address _treasury) external onlyOwner {
        require(_treasury != address(0), "FeeCollector: invalid address");
        address oldTreasury = treasury;
        treasury = _treasury;
        emit TreasuryUpdated(oldTreasury, _treasury);
    }

    /// @notice 授权手续费来源（协议模块）
    /// @param source 模块合约地址
    function authorizeSource(address source) external onlyOwner {
        require(source != address(0), "FeeCollector: invalid source address");
        authorizedSources[source] = true;
        emit SourceAuthorized(source);
    }

    /// @notice 撤销手续费来源授权
    /// @param source 模块合约地址
    function revokeSource(address source) external onlyOwner {
        authorizedSources[source] = false;
        emit SourceRevoked(source);
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
