// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IReySwap} from "../interfaces/IReySwap.sol";

/// @title ProtocolOwnedLiquidity - 协议自有流动性 (POL) 管理
/// @notice 协议自身拥有的 LP 头寸管理，减少对外部 LP 的依赖
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 核心理念 (OlympusDAO 模型的 ReyFi 版):
///   传统 DEX: 流动性来自逐利的外部 LP → 收益一降就撤 → 流动性不稳定
///   ReyFi POL: 协议自身通过债券销售收入积累 LP 头寸 → 永久流动性
///
/// 资金来源:
///   1. 协议债券销售收入 (50% 用于添加 LP)
///   2. DAO 金库拨款
///   3. FeeCollector 协议收入的一部分
///
/// POL 管理策略:
///   - 添加流动性: 协议债券收入自动添加 REY/stablecoin LP
///   - 收益再投资: LP 手续费自动复利
///   - 紧急撤出: 仅在极端情况下由 DAO 投票决定
///
/// 安全控制:
///   - 所有操作需通过 DAO 治理 (TimeLock)
///   - 每日最大撤出上限 (防止治理攻击)
///   - 手续费收入自动复利，不可提取到非协议地址
contract ProtocolOwnedLiquidity is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    /// @notice 基点精度
    uint256 public constant BASIS_POINTS = 10000;

    /// @notice 每日最大撤出比例 (默认 500 = 5%)
    uint256 public constant MAX_DAILY_WITHDRAWAL_BPS = 500;

    // ============ 状态变量 ============

    /// @notice REY 代币
    IERC20 public reyToken;

    /// @notice ReySwap 路由 (用于添加/撤出流动性)
    address public reyRouter;

    /// @notice ReySwap 工厂 (查询 Pair 地址)
    address public reyFactory;

    /// @notice 授权的资金来源 (BondFactory, FeeCollector 等)
    mapping(address => bool) public authorizedSources;

    // --- POL 头寸追踪 ---

    /// @notice LP 代币 → 协议持有的 LP 数量
    mapping(address => uint256) public polBalance;

    /// @notice LP 代币 → 累计添加的底层资产价值 (用于计算 POL 增长)
    mapping(address => uint256) public totalDeposited;

    /// @notice LP 代币 → 最后一次撤出时间 (每日限额控制)
    mapping(address => uint256) public lastWithdrawalTime;

    /// @notice LP 代币 → 当日已撤出量
    mapping(address => uint256) public dailyWithdrawn;

    /// @notice 所有 POL 管理的 LP 代币列表
    address[] public polTokens;

    /// @notice LP 代币是否已注册
    mapping(address => bool) public isPolToken;

    // ============ 事件 ============

    event LiquidityAdded(
        address indexed lpToken,
        address indexed tokenA,
        address indexed tokenB,
        uint256 amountA,
        uint256 amountB,
        uint256 liquidity
    );
    event LiquidityRemoved(
        address indexed lpToken,
        uint256 liquidity,
        uint256 amountA,
        uint256 amountB
    );
    event FundsReceived(address indexed source, address indexed token, uint256 amount);
    event SourceAuthorized(address indexed source);
    event SourceRevoked(address indexed source);

    // ============ 升级预留存储空间 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化合约
    /// @param _reyToken   REY 代币地址
    /// @param _reyRouter  ReySwap 路由地址
    /// @param _reyFactory ReySwap 工厂地址
    /// @param _owner      合约所有者 (后续转至 TimeLock)
    function initialize(
        address _reyToken,
        address _reyRouter,
        address _reyFactory,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(_reyToken != address(0), "POL: invalid REY token");
        require(_reyRouter != address(0), "POL: invalid ReyRouter");
        require(_reyFactory != address(0), "POL: invalid ReyFactory");

        reyToken = IERC20(_reyToken);
        reyRouter = _reyRouter;
        reyFactory = _reyFactory;
    }

    // ============ 接收资金 ============

    /// @notice 接收来自授权来源 (BondFactory 等) 的资金
    /// @dev 资金暂存在本合约, 等待 addLiquidity 操作
    /// @param token  代币地址
    /// @param amount 数量
    function receiveFunds(address token, uint256 amount) external nonReentrant {
        require(
            authorizedSources[msg.sender] || msg.sender == owner(),
            "POL: unauthorized source"
        );
        require(amount > 0, "POL: amount must > 0");

        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);

        emit FundsReceived(msg.sender, token, amount);
    }

    // ============ 流动性管理 ============

    /// @notice 用合约中的代币添加流动性 (协议自有 LP)
    /// @dev 仅 DAO 治理 (TimeLock) 可调用
    /// @param tokenA       代币 A 地址
    /// @param tokenB       代币 B 地址
    /// @param amountA      代币 A 数量
    /// @param amountB      代币 B 数量
    /// @param amountAMin   代币 A 最小接受量 (滑点保护)
    /// @param amountBMin   代币 B 最小接受量 (滑点保护)
    /// @return liquidity   获得的 LP 代币数量
    function addLiquidity(
        address tokenA,
        address tokenB,
        uint256 amountA,
        uint256 amountB,
        uint256 amountAMin,
        uint256 amountBMin
    ) external onlyOwner nonReentrant returns (uint256 liquidity) {
        require(amountA > 0 && amountB > 0, "POL: amounts must > 0");

        // 授权 Router 使用代币
        IERC20(tokenA).safeIncreaseAllowance(reyRouter, amountA);
        IERC20(tokenB).safeIncreaseAllowance(reyRouter, amountB);

        // 通过 Router 添加流动性
        (uint256 usedA, uint256 usedB, uint256 liq) = IReySwap(reyRouter).addLiquidity(
            tokenA,
            tokenB,
            amountA,
            amountB,
            amountAMin,
            amountBMin,
            address(this),
            block.timestamp + 300 // 5 分钟 deadline
        );

        // 获取 LP Token 地址并追踪
        address lpToken = _getPairAddress(tokenA, tokenB);
        if (!isPolToken[lpToken]) {
            polTokens.push(lpToken);
            isPolToken[lpToken] = true;
        }

        polBalance[lpToken] += liq;
        totalDeposited[lpToken] += usedA + usedB; // 简化: 记录底层资产总量

        liquidity = liq;

        emit LiquidityAdded(lpToken, tokenA, tokenB, usedA, usedB, liq);
    }

    /// @notice 紧急撤出流动性 (每日限额 5%)
    /// @dev 仅 DAO 治理 (TimeLock) 可调用, 且受每日限额约束
    /// @param tokenA    代币 A 地址
    /// @param tokenB    代币 B 地址
    /// @param liquidity 撤出的 LP 数量
    /// @param amountAMin 代币 A 最小接受量
    /// @param amountBMin 代币 B 最小接受量
    function removeLiquidity(
        address tokenA,
        address tokenB,
        uint256 liquidity,
        uint256 amountAMin,
        uint256 amountBMin
    ) external onlyOwner nonReentrant {
        address lpToken = _getPairAddress(tokenA, tokenB);
        require(polBalance[lpToken] >= liquidity, "POL: insufficient LP balance");

        // 每日撤出限额检查
        _checkDailyLimit(lpToken, liquidity);

        // 授权 Router
        IERC20(lpToken).safeIncreaseAllowance(reyRouter, liquidity);

        // 撤出流动性
        (uint256 amountA, uint256 amountB) = IReySwap(reyRouter).removeLiquidity(
            tokenA,
            tokenB,
            liquidity,
            amountAMin,
            amountBMin,
            address(this),
            block.timestamp + 300
        );

        polBalance[lpToken] -= liquidity;

        emit LiquidityRemoved(lpToken, liquidity, amountA, amountB);
    }

    // ============ 每日限额检查 ============

    /// @dev 检查并更新每日撤出限额
    ///      每日最多撤出 POL 总量的 5%
    function _checkDailyLimit(address lpToken, uint256 amount) internal {
        // 重置日计数器 (如果已过一天)
        if (block.timestamp >= lastWithdrawalTime[lpToken] + 1 days) {
            dailyWithdrawn[lpToken] = 0;
            lastWithdrawalTime[lpToken] = block.timestamp;
        }

        uint256 maxDaily = (polBalance[lpToken] * MAX_DAILY_WITHDRAWAL_BPS) / BASIS_POINTS;
        require(
            dailyWithdrawn[lpToken] + amount <= maxDaily,
            "POL: exceeds daily withdrawal limit (5%)"
        );

        dailyWithdrawn[lpToken] += amount;
    }

    // ============ 查询操作 ============

    /// @notice 获取协议持有的 LP 数量
    function getPOLBalance(address lpToken) external view returns (uint256) {
        return polBalance[lpToken];
    }

    /// @notice 获取所有 POL 管理的 LP 代币列表
    function getPOLTokens() external view returns (address[] memory) {
        return polTokens;
    }

    /// @notice 获取某 LP 代币的每日剩余可撤出量
    function getRemainingDailyWithdrawal(address lpToken) external view returns (uint256) {
        uint256 maxDaily = (polBalance[lpToken] * MAX_DAILY_WITHDRAWAL_BPS) / BASIS_POINTS;
        if (block.timestamp >= lastWithdrawalTime[lpToken] + 1 days) {
            return maxDaily; // 新的一天, 完整限额
        }
        if (dailyWithdrawn[lpToken] >= maxDaily) return 0;
        return maxDaily - dailyWithdrawn[lpToken];
    }

    // ============ 管理操作 ============

    /// @notice 授权资金来源
    function authorizeSource(address source) external onlyOwner {
        require(source != address(0), "POL: invalid source");
        authorizedSources[source] = true;
        emit SourceAuthorized(source);
    }

    /// @notice 撤销资金来源授权
    function revokeSource(address source) external onlyOwner {
        authorizedSources[source] = false;
        emit SourceRevoked(source);
    }

    /// @notice 更新 ReyRouter 地址
    function setReyRouter(address _reyRouter) external onlyOwner {
        require(_reyRouter != address(0), "POL: invalid router");
        reyRouter = _reyRouter;
    }

    // ============ 内部函数 ============

    /// @dev 获取交易对 LP Token 地址 (通过 Factory 查询)
    function _getPairAddress(address tokenA, address tokenB) internal view returns (address) {
        // 简化: 直接调用 Factory 的 getPair
        (bool success, bytes memory data) = reyFactory.staticcall(
            abi.encodeWithSignature("getPair(address,address)", tokenA, tokenB)
        );
        require(success && data.length >= 32, "POL: pair not found");
        return abi.decode(data, (address));
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
