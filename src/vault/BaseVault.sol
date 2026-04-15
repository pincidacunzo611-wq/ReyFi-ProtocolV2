// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import "../interfaces/IReyVault.sol";
import "../interfaces/IVeREY.sol";

/// @title BaseVault - 基础金库 (ERC-4626 风格)
/// @notice 用户存入底层资产获得 vToken 份额，金库通过策略投资获取收益
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// ERC-4626 核心公式:
///   shares = assets × totalShares / totalAssets
///   assets = shares × totalAssets / totalShares
///
/// 设计:
///   - 每个 BaseVault 实例对应一种底层资产 + 一个风险层级
///   - vToken 是 ERC-20，可作为 ReyLend 抵押物或在 ReySwap 交易
///   - 通过 StrategyManager 管理多个策略的资金分配
///   - veREY 门槛: Growth 层需 1,000 veREY，Aggressive 层需 10,000 veREY
///
/// 收益来源 (根据层级):
///   Stable:     ReyLend 存款生息 + 债券收益
///   Growth:     LP 自动复利 + 借贷套利
///   Aggressive: 杠杆 LP + 期权卖方策略 (Phase 4+)
contract BaseVault is
    IReyVault,
    ERC20Upgradeable,
    UUPSUpgradeable,
    OwnableUpgradeable,
    ReentrancyGuard
{
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;

    /// @notice 管理费 (年化, 基点), 默认 2% = 200 bps
    uint256 public constant MANAGEMENT_FEE_BPS = 200;
    /// @notice 绩效费 (基于利润, 基点), 默认 20% = 2000 bps
    uint256 public constant PERFORMANCE_FEE_BPS = 2000;
    uint256 public constant BPS_DENOMINATOR = 10000;

    /// @notice 一年的秒数 (近似)
    uint256 public constant SECONDS_PER_YEAR = 365 days;

    // ============ 状态变量 ============

    /// @notice 底层资产
    IERC20 public underlyingAsset;
    /// @notice veREY 合约引用
    IVeREY public veREY;
    /// @notice 策略管理器
    address public strategyManager;
    /// @notice 手续费接收地址 (FeeCollector)
    address public feeReceiver;

    /// @notice 金库风险层级
    VaultTier public override tier;
    /// @notice 进入金库所需最低 veREY 余额
    uint256 public override minVeREY;

    /// @notice 金库跟踪的总底层资产 (含策略中的)
    uint256 private _totalManagedAssets;
    /// @notice 上次收取管理费的时间
    uint256 public lastFeeCollectionTime;
    /// @notice 历史最高水位 (用于计算绩效费)
    uint256 public highWaterMark;

    /// @notice 策略地址列表
    address[] public strategies;
    /// @notice 策略 → 是否已启用
    mapping(address => bool) public isStrategy;
    /// @notice 策略 → 分配的资产数量
    mapping(address => uint256) public strategyAllocation;

    // ============ 事件 ============

    event Deposited(address indexed user, uint256 assets, uint256 shares);
    event Redeemed(address indexed user, uint256 shares, uint256 assets);
    event StrategyAdded(address indexed strategy);
    event StrategyRemoved(address indexed strategy);
    event FundsAllocated(address indexed strategy, uint256 amount);
    event FundsRecalled(address indexed strategy, uint256 amount);
    event FeesCollected(uint256 managementFee, uint256 performanceFee);
    event YieldReported(address indexed strategy, uint256 gain, uint256 loss);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化金库
    /// @param _asset         底层资产地址
    /// @param _veREY         veREY 合约地址
    /// @param _feeReceiver   手续费接收地址
    /// @param _tier          金库层级
    /// @param _minVeREY      进入所需最低 veREY
    /// @param _name          vToken 名称 (如 "ReyFi Stable USDC Vault")
    /// @param _symbol        vToken 符号 (如 "rvUSDC-S")
    /// @param _owner         合约所有者
    function initialize(
        address _asset,
        address _veREY,
        address _feeReceiver,
        VaultTier _tier,
        uint256 _minVeREY,
        string memory _name,
        string memory _symbol,
        address _owner
    ) external initializer {
        __ERC20_init(_name, _symbol);
        __Ownable_init(_owner);

        require(_asset != address(0), "BaseVault: invalid asset");
        require(_veREY != address(0), "BaseVault: invalid veREY");
        require(_feeReceiver != address(0), "BaseVault: invalid fee receiver");

        underlyingAsset = IERC20(_asset);
        veREY = IVeREY(_veREY);
        feeReceiver = _feeReceiver;
        tier = _tier;
        minVeREY = _minVeREY;
        lastFeeCollectionTime = block.timestamp;
    }

    // ============ ERC-4626 核心操作 ============

    /// @inheritdoc IReyVault
    /// @dev 存入底层资产，铸造等比例 vToken 份额
    ///      检查 veREY 门槛 → 计算份额 → 转入资产 → 铸造 vToken
    function deposit(
        uint256 assets,
        address receiver
    ) external override nonReentrant returns (uint256 shares) {
        require(assets > 0, "BaseVault: zero deposit");
        _enforceVeREYGate(msg.sender);

        // 收取累积费用 (让份额计算更准确)
        _collectFees();

        shares = convertToShares(assets);
        require(shares > 0, "BaseVault: zero shares");

        underlyingAsset.safeTransferFrom(msg.sender, address(this), assets);
        _totalManagedAssets += assets;

        _mint(receiver, shares);

        // 更新高水位
        _updateHighWaterMark();

        emit Deposited(msg.sender, assets, shares);
    }

    /// @inheritdoc IReyVault
    /// @dev 销毁 vToken 份额，返还等比例底层资产
    ///      若金库闲置资金不足，需从策略中回收
    function redeem(
        uint256 shares,
        address receiver,
        address owner_
    ) external override nonReentrant returns (uint256 assets) {
        require(shares > 0, "BaseVault: zero shares");
        require(balanceOf(owner_) >= shares, "BaseVault: insufficient shares");

        // 如果调用者不是份额所有者，检查授权
        if (msg.sender != owner_) {
            uint256 allowed = allowance(owner_, msg.sender);
            require(allowed >= shares, "BaseVault: insufficient allowance");
            _spendAllowance(owner_, msg.sender, shares);
        }

        _collectFees();

        assets = convertToAssets(shares);
        require(assets > 0, "BaseVault: zero assets");

        // 确保金库有足够闲置资金
        uint256 idle = _idleAssets();
        if (idle < assets) {
            // 从策略中回收不足部分
            _recallFromStrategies(assets - idle);
        }

        _burn(owner_, shares);
        _totalManagedAssets -= assets;

        underlyingAsset.safeTransfer(receiver, assets);

        emit Redeemed(msg.sender, shares, assets);
    }

    // ============ ERC-4626 查询 ============

    /// @inheritdoc IReyVault
    function asset() external view override returns (address) {
        return address(underlyingAsset);
    }

    /// @inheritdoc IReyVault
    function totalAssets() public view override returns (uint256) {
        return _totalManagedAssets;
    }

    /// @inheritdoc IReyVault
    /// @dev shares = assets × totalSupply / totalAssets  (空金库 1:1)
    function convertToShares(
        uint256 assets
    ) public view override returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0 || _totalManagedAssets == 0) {
            return assets; // 初始 1:1
        }
        return (assets * supply) / _totalManagedAssets;
    }

    /// @inheritdoc IReyVault
    /// @dev assets = shares × totalAssets / totalSupply
    function convertToAssets(
        uint256 shares
    ) public view override returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) {
            return shares; // 初始 1:1
        }
        return (shares * _totalManagedAssets) / supply;
    }

    // ============ 策略管理 (仅 Owner / StrategyManager) ============

    /// @notice 设置策略管理器地址
    function setStrategyManager(address _strategyManager) external onlyOwner {
        require(_strategyManager != address(0), "BaseVault: zero address");
        strategyManager = _strategyManager;
    }

    /// @notice 添加策略
    /// @param strategy 策略合约地址
    function addStrategy(address strategy) external onlyOwner {
        require(strategy != address(0), "BaseVault: zero address");
        require(!isStrategy[strategy], "BaseVault: strategy exists");
        strategies.push(strategy);
        isStrategy[strategy] = true;
        emit StrategyAdded(strategy);
    }

    /// @notice 移除策略 (需先回收该策略的全部资金)
    /// @param strategy 策略合约地址
    function removeStrategy(address strategy) external onlyOwner {
        require(isStrategy[strategy], "BaseVault: strategy not found");
        require(
            strategyAllocation[strategy] == 0,
            "BaseVault: recall funds first"
        );

        isStrategy[strategy] = false;

        // 从数组中移除
        uint256 len = strategies.length;
        for (uint256 i = 0; i < len; i++) {
            if (strategies[i] == strategy) {
                strategies[i] = strategies[len - 1];
                strategies.pop();
                break;
            }
        }

        emit StrategyRemoved(strategy);
    }

    /// @notice 将闲置资金分配到策略
    /// @dev 仅 owner 或 strategyManager 可调用
    /// @param strategy 目标策略
    /// @param amount   分配金额
    function allocateToStrategy(address strategy, uint256 amount) external {
        require(
            msg.sender == owner() || msg.sender == strategyManager,
            "BaseVault: unauthorized"
        );
        require(isStrategy[strategy], "BaseVault: strategy not found");
        require(amount <= _idleAssets(), "BaseVault: insufficient idle");

        underlyingAsset.safeTransfer(strategy, amount);
        strategyAllocation[strategy] += amount;

        emit FundsAllocated(strategy, amount);
    }

    /// @notice 从策略回收资金
    /// @param strategy 策略地址
    /// @param amount   回收金额
    function recallFromStrategy(address strategy, uint256 amount) external {
        require(
            msg.sender == owner() || msg.sender == strategyManager,
            "BaseVault: unauthorized"
        );
        _recallFromSingleStrategy(strategy, amount);
    }

    /// @notice 策略汇报收益/亏损 (由策略合约或 strategyManager 调用)
    /// @param strategy 策略地址
    /// @param gain     收益
    /// @param loss     亏损
    function reportYield(
        address strategy,
        uint256 gain,
        uint256 loss
    ) external {
        require(
            msg.sender == owner() ||
                msg.sender == strategyManager ||
                msg.sender == strategy,
            "BaseVault: unauthorized"
        );
        require(isStrategy[strategy], "BaseVault: strategy not found");

        if (gain > 0) {
            _totalManagedAssets += gain;
            strategyAllocation[strategy] += gain;
        }
        if (loss > 0) {
            uint256 allocLoss = loss > strategyAllocation[strategy]
                ? strategyAllocation[strategy]
                : loss;
            _totalManagedAssets -= allocLoss;
            strategyAllocation[strategy] -= allocLoss;
        }

        emit YieldReported(strategy, gain, loss);
    }

    // ============ 费用管理 ============

    /// @notice 手动触发费用收取
    function collectFees() external {
        _collectFees();
    }

    /// @notice 更新手续费接收地址
    function setFeeReceiver(address _feeReceiver) external onlyOwner {
        require(_feeReceiver != address(0), "BaseVault: zero address");
        feeReceiver = _feeReceiver;
    }

    // ============ 查询 ============

    /// @notice 金库闲置资金 (未分配到策略的部分)
    function idleAssets() external view returns (uint256) {
        return _idleAssets();
    }

    /// @notice 获取所有策略地址
    function getStrategies() external view returns (address[] memory) {
        return strategies;
    }

    /// @notice 获取策略数量
    function strategyCount() external view returns (uint256) {
        return strategies.length;
    }

    /// @notice 每份份额对应的底层资产数量 (即 share price)
    function pricePerShare() external view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return PRECISION;
        return (_totalManagedAssets * PRECISION) / supply;
    }

    // ============ 内部函数 ============

    /// @dev 检查 veREY 门槛
    function _enforceVeREYGate(address user) internal view {
        if (minVeREY > 0) {
            require(
                veREY.balanceOf(user) >= minVeREY,
                "BaseVault: insufficient veREY for this vault tier"
            );
        }
    }

    /// @dev 金库当前闲置资金 = 合约持有的底层资产余额
    function _idleAssets() internal view returns (uint256) {
        return underlyingAsset.balanceOf(address(this));
    }

    /// @dev 从策略中回收资金，按比例从各策略提取
    function _recallFromStrategies(uint256 amount) internal {
        uint256 remaining = amount;
        uint256 len = strategies.length;

        for (uint256 i = 0; i < len && remaining > 0; i++) {
            address strat = strategies[i];
            uint256 allocated = strategyAllocation[strat];
            if (allocated == 0) continue;

            uint256 toRecall = remaining > allocated ? allocated : remaining;
            _recallFromSingleStrategy(strat, toRecall);
            remaining -= toRecall;
            if (remaining == 0) break;
        }

        require(remaining == 0, "BaseVault: insufficient strategy funds");
    }

    /// @dev 从单个策略回收资金
    function _recallFromSingleStrategy(
        address strategy,
        uint256 amount
    ) internal {
        require(isStrategy[strategy], "BaseVault: strategy not found");
        require(
            strategyAllocation[strategy] >= amount,
            "BaseVault: insufficient in strategy"
        );

        // 调用策略的 withdraw 方法将资金返回金库
        // 策略合约需实现 withdraw(uint256) returns (uint256)
        (bool success, bytes memory data) = strategy.call(
            abi.encodeWithSignature("withdraw(uint256)", amount)
        );
        require(success, "BaseVault: strategy recall failed");
        uint256 actualAmount = abi.decode(data, (uint256));

        strategyAllocation[strategy] -= actualAmount;

        emit FundsRecalled(strategy, actualAmount);
    }

    /// @dev 收取管理费 + 绩效费 (通过增发份额的方式)
    ///
    /// 管理费: 按时间比例收取年化 2% 的 totalAssets
    ///   fee_shares = totalSupply × (fee_rate × elapsed / SECONDS_PER_YEAR) / (1 - fee_rate × elapsed / SECONDS_PER_YEAR)
    ///
    /// 绩效费: 当每份资产价格超过历史高水位时收取 20%
    function _collectFees() internal {
        uint256 elapsed = block.timestamp - lastFeeCollectionTime;
        if (elapsed == 0) return;
        lastFeeCollectionTime = block.timestamp;

        uint256 supply = totalSupply();
        if (supply == 0 || _totalManagedAssets == 0) return;

        // ---- 管理费 ----
        // managementFeeAmount = totalAssets × feeRate × elapsed / SECONDS_PER_YEAR
        uint256 managementFeeAssets = (_totalManagedAssets *
            MANAGEMENT_FEE_BPS *
            elapsed) / (BPS_DENOMINATOR * SECONDS_PER_YEAR);

        uint256 managementFeeShares = 0;
        if (managementFeeAssets > 0) {
            managementFeeShares = convertToShares(managementFeeAssets);
        }

        // ---- 绩效费 ----
        uint256 performanceFeeShares = 0;
        uint256 currentPPS = (_totalManagedAssets * PRECISION) / supply;

        if (currentPPS > highWaterMark && highWaterMark > 0) {
            uint256 gain = currentPPS - highWaterMark;
            uint256 gainAssets = (gain * supply) / PRECISION;
            uint256 perfFeeAssets = (gainAssets * PERFORMANCE_FEE_BPS) /
                BPS_DENOMINATOR;
            if (perfFeeAssets > 0) {
                performanceFeeShares = convertToShares(perfFeeAssets);
            }
        }

        // 铸造费用份额给 feeReceiver
        uint256 totalFeeShares = managementFeeShares + performanceFeeShares;
        if (totalFeeShares > 0) {
            _mint(feeReceiver, totalFeeShares);
            emit FeesCollected(managementFeeShares, performanceFeeShares);
        }
    }

    /// @dev 更新高水位
    function _updateHighWaterMark() internal {
        uint256 supply = totalSupply();
        if (supply == 0) return;
        uint256 currentPPS = (_totalManagedAssets * PRECISION) / supply;
        if (currentPPS > highWaterMark) {
            highWaterMark = currentPPS;
        }
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address) internal override onlyOwner {}
}
