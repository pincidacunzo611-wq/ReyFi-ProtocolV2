// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IPriceOracle.sol";
import "../interfaces/IRiskEngine.sol";
import "../interfaces/IVeREY.sol";
import "./RToken.sol";
import "./DebtToken.sol";
import "./InterestRateModel.sol";

/// @title LendingPool - 借贷池核心
/// @notice Aave 式超额抵押借贷 + 动态利率 + veREY 利率折扣
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 核心功能:
///   deposit  → 存入资产，获得 rToken
///   withdraw → 销毁 rToken，取回资产
///   borrow   → 超额抵押借款，铸造 DebtToken
///   repay    → 还款销毁 DebtToken
///
/// veREY 利率折扣:
///   实际利率 = 基础利率 × (1 - min(veREY_balance / veREY_threshold, 0.5))
///   即 veREY 越多，借款利率最高降低 50%
///
/// 健康因子:
///   HF = Σ(collateral_value × LTV) / Σ(debt_value)
///   HF < 1 → 可被清算
contract LendingPool is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============
    uint256 public constant PRECISION = 1e18;
    uint256 public constant HEALTH_FACTOR_THRESHOLD = 1e18; // HF < 1.0 触发清算
    uint256 public constant VEREY_DISCOUNT_THRESHOLD = 100_000e18;
    uint256 public constant MAX_DISCOUNT = 5000; // 最大 50% 折扣 (基点)

    // ============ 数据结构 ============

    /// @notice 市场信息
    struct Market {
        address rToken;               // rToken 地址
        address debtToken;            // DebtToken 地址
        address interestRateModel;    // 利率模型
        uint256 totalDeposits;        // 总存款（底层资产单位）
        uint256 totalBorrows;         // 总借款（底层资产单位）
        uint256 totalReserves;        // 协议储备
        uint256 borrowIndex;          // 借款指数 (1e18 初始)
        uint256 lastAccrualTime;      // 上次利息累计时间
        uint256 reserveFactor;        // 储备金率 (基点, 如 1000 = 10%)
        bool isActive;
    }

    // ============ 状态变量 ============

    IPriceOracle public priceOracle;
    IRiskEngine public riskEngine;
    IVeREY public veREY;
    address public liquidationEngine;

    /// @notice 资产 → 市场信息
    mapping(address => Market) public markets;
    /// @notice 已注册的资产列表
    address[] public marketAssets;
    /// @notice 用户是否将某资产作为抵押品: user → asset → bool
    mapping(address => mapping(address => bool)) public userCollateralEnabled;

    // ============ 事件 ============
    event MarketCreated(address indexed asset, address rToken, address debtToken);
    event Deposited(address indexed user, address indexed asset, uint256 amount, uint256 rTokenMinted);
    event Withdrawn(address indexed user, address indexed asset, uint256 amount, uint256 rTokenBurned);
    event Borrowed(address indexed user, address indexed asset, uint256 amount);
    event Repaid(address indexed user, address indexed asset, uint256 amount);
    event CollateralToggled(address indexed user, address indexed asset, bool enabled);
    event InterestAccrued(address indexed asset, uint256 borrowIndex, uint256 interestAccumulated);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() { _disableInitializers(); }

    function initialize(
        address _priceOracle,
        address _riskEngine,
        address _veREY,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);
        require(_priceOracle != address(0) && _riskEngine != address(0) && _veREY != address(0),
            "LendingPool: ZERO_ADDRESS");
        priceOracle = IPriceOracle(_priceOracle);
        riskEngine = IRiskEngine(_riskEngine);
        veREY = IVeREY(_veREY);
    }

    // ============ 市场管理 ============

    /// @notice 创建新市场（添加可借贷资产）
    function createMarket(
        address asset,
        address rToken_,
        address debtToken_,
        address interestRateModel_,
        uint256 reserveFactor_
    ) external onlyOwner {
        require(!markets[asset].isActive, "LendingPool: market exists");
        require(reserveFactor_ <= 5000, "LendingPool: reserve factor too high");

        markets[asset] = Market({
            rToken: rToken_,
            debtToken: debtToken_,
            interestRateModel: interestRateModel_,
            totalDeposits: 0,
            totalBorrows: 0,
            totalReserves: 0,
            borrowIndex: PRECISION, // 初始指数 = 1.0
            lastAccrualTime: block.timestamp,
            reserveFactor: reserveFactor_,
            isActive: true
        });
        marketAssets.push(asset);
        emit MarketCreated(asset, rToken_, debtToken_);
    }

    function setLiquidationEngine(address _engine) external onlyOwner {
        liquidationEngine = _engine;
    }

    function setInterestRateModel(address asset, address model) external onlyOwner {
        require(markets[asset].isActive, "LendingPool: market not active");
        accrueInterest(asset);
        markets[asset].interestRateModel = model;
    }

    // ============ 存取操作 ============

    /// @notice 存入资产获得 rToken
    function deposit(address asset, uint256 amount) external nonReentrant {
        Market storage market = markets[asset];
        require(market.isActive, "LendingPool: market not active");
        require(amount > 0, "LendingPool: amount must be > 0");

        accrueInterest(asset);

        // 计算应铸造的 rToken 数量
        uint256 rTokenAmount = _underlyingToRToken(asset, amount);

        // 转入底层资产
        IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
        market.totalDeposits += amount;

        // 铸造 rToken
        RToken(market.rToken).mint(msg.sender, rTokenAmount);

        emit Deposited(msg.sender, asset, amount, rTokenAmount);
    }

    /// @notice 取回存款（销毁 rToken）
    function withdraw(address asset, uint256 rTokenAmount) external nonReentrant {
        Market storage market = markets[asset];
        require(market.isActive, "LendingPool: market not active");
        require(rTokenAmount > 0, "LendingPool: amount must be > 0");

        accrueInterest(asset);

        // 计算对应的底层资产数量
        uint256 underlyingAmount = _rTokenToUnderlying(asset, rTokenAmount);
        require(underlyingAmount <= market.totalDeposits, "LendingPool: insufficient liquidity");

        // 销毁 rToken
        RToken(market.rToken).burn(msg.sender, rTokenAmount);
        market.totalDeposits -= underlyingAmount;

        // 检查取款后健康因子
        if (userCollateralEnabled[msg.sender][asset]) {
            require(_healthFactor(msg.sender) >= HEALTH_FACTOR_THRESHOLD,
                "LendingPool: withdrawal would make position unhealthy");
        }

        // 转出底层资产
        IERC20(asset).safeTransfer(msg.sender, underlyingAmount);

        emit Withdrawn(msg.sender, asset, underlyingAmount, rTokenAmount);
    }

    // ============ 借还操作 ============

    /// @notice 借款
    function borrow(address asset, uint256 amount) external nonReentrant {
        Market storage market = markets[asset];
        require(market.isActive, "LendingPool: market not active");
        require(amount > 0 && amount <= market.totalDeposits, "LendingPool: invalid amount");

        IRiskEngine.AssetConfig memory config = riskEngine.getAssetConfig(asset);
        require(config.isBorrowable, "LendingPool: asset not borrowable");

        accrueInterest(asset);

        // 铸造债务代币
        DebtToken(market.debtToken).mint(msg.sender, amount, market.borrowIndex);
        market.totalBorrows += amount;
        market.totalDeposits -= amount;

        // 检查健康因子
        require(_healthFactor(msg.sender) >= HEALTH_FACTOR_THRESHOLD,
            "LendingPool: insufficient collateral");

        // 转出借款
        IERC20(asset).safeTransfer(msg.sender, amount);

        emit Borrowed(msg.sender, asset, amount);
    }

    /// @notice 还款
    function repay(address asset, uint256 amount) external nonReentrant {
        Market storage market = markets[asset];
        require(market.isActive, "LendingPool: market not active");

        accrueInterest(asset);

        // 获取用户当前债务
        uint256 currentDebt = DebtToken(market.debtToken).balanceOf(msg.sender, market.borrowIndex);
        uint256 repayAmount = amount > currentDebt ? currentDebt : amount;
        require(repayAmount > 0, "LendingPool: nothing to repay");

        // 转入还款
        IERC20(asset).safeTransferFrom(msg.sender, address(this), repayAmount);

        // 销毁债务代币
        DebtToken(market.debtToken).burn(msg.sender, repayAmount, market.borrowIndex);
        market.totalBorrows -= repayAmount;
        market.totalDeposits += repayAmount;

        emit Repaid(msg.sender, asset, repayAmount);
    }

    // ============ 抵押品管理 ============

    /// @notice 启用/禁用某资产作为抵押品
    function toggleCollateral(address asset, bool enable) external {
        require(markets[asset].isActive, "LendingPool: market not active");

        if (!enable) {
            // 禁用抵押品时检查健康因子
            userCollateralEnabled[msg.sender][asset] = false;
            uint256 hf = _healthFactor(msg.sender);
            if (hf < HEALTH_FACTOR_THRESHOLD) {
                userCollateralEnabled[msg.sender][asset] = true;
                revert("LendingPool: cannot disable, position would be unhealthy");
            }
        } else {
            userCollateralEnabled[msg.sender][asset] = true;
        }

        emit CollateralToggled(msg.sender, asset, enable);
    }

    // ============ 利息累计 ============

    /// @notice 累计某资产的利息
    function accrueInterest(address asset) public {
        Market storage market = markets[asset];
        if (block.timestamp == market.lastAccrualTime) return;

        uint256 elapsed = block.timestamp - market.lastAccrualTime;
        market.lastAccrualTime = block.timestamp;

        if (market.totalBorrows == 0) return;

        // 获取每秒利率
        uint256 ratePerSecond = InterestRateModel(market.interestRateModel)
            .getBorrowRatePerSecond(market.totalDeposits, market.totalBorrows);

        // 利息 = totalBorrows × rate × elapsed
        uint256 interest = (market.totalBorrows * ratePerSecond * elapsed) / PRECISION;

        // 储备金
        uint256 reserveIncrease = (interest * market.reserveFactor) / 10000;

        market.totalBorrows += interest;
        market.totalDeposits += interest - reserveIncrease;
        market.totalReserves += reserveIncrease;

        // 更新借款指数
        market.borrowIndex += (market.borrowIndex * ratePerSecond * elapsed) / PRECISION;

        emit InterestAccrued(asset, market.borrowIndex, interest);
    }

    // ============ 清算接口 ============

    /// @notice 清算不健康头寸（仅 LiquidationEngine 可调用）
    function liquidate(
        address borrower,
        address collateralAsset,
        address debtAsset,
        uint256 debtToCover
    ) external nonReentrant {
        require(msg.sender == liquidationEngine, "LendingPool: only liquidation engine");
        require(_healthFactor(borrower) < HEALTH_FACTOR_THRESHOLD, "LendingPool: position healthy");

        Market storage debtMarket = markets[debtAsset];
        Market storage collateralMarket = markets[collateralAsset];

        accrueInterest(debtAsset);
        accrueInterest(collateralAsset);

        IRiskEngine.AssetConfig memory collateralConfig = riskEngine.getAssetConfig(collateralAsset);
        uint256 liquidationPenalty = collateralConfig.liquidationPenalty; // basis points

        // 计算清算获得的抵押品数量（含清算奖励）
        uint256 debtPrice = priceOracle.getPrice(debtAsset);
        uint256 collateralPrice = priceOracle.getPrice(collateralAsset);
        uint256 collateralAmount = (debtToCover * debtPrice * (10000 + liquidationPenalty))
            / (collateralPrice * 10000);

        // 转入还款
        IERC20(debtAsset).safeTransferFrom(msg.sender, address(this), debtToCover);

        // 销毁债务
        DebtToken(debtMarket.debtToken).burn(borrower, debtToCover, debtMarket.borrowIndex);
        debtMarket.totalBorrows -= debtToCover;
        debtMarket.totalDeposits += debtToCover;

        // 转移抵押品（销毁借款人 rToken，铸造给清算人）
        uint256 rTokenAmount = _underlyingToRToken(collateralAsset, collateralAmount);
        RToken(collateralMarket.rToken).burn(borrower, rTokenAmount);
        RToken(collateralMarket.rToken).mint(msg.sender, rTokenAmount);
    }

    // ============ 查询 ============

    /// @notice 获取用户健康因子
    function getHealthFactor(address user) external view returns (uint256) {
        return _healthFactor(user);
    }

    /// @notice 获取用户在某资产上的存款余额
    function getUserDeposit(address user, address asset) external view returns (uint256) {
        Market memory market = markets[asset];
        if (market.rToken == address(0)) return 0;
        uint256 rTokenBalance = IERC20(market.rToken).balanceOf(user);
        if (rTokenBalance == 0) return 0;
        return _rTokenToUnderlying(asset, rTokenBalance);
    }

    /// @notice 获取用户在某资产上的债务余额
    function getUserDebt(address user, address asset) external view returns (uint256) {
        Market memory market = markets[asset];
        if (market.debtToken == address(0)) return 0;
        return DebtToken(market.debtToken).balanceOf(user, market.borrowIndex);
    }

    /// @notice 获取用户借款利率（含 veREY 折扣）
    function getUserBorrowRate(address user, address asset) external view returns (uint256) {
        Market memory market = markets[asset];
        uint256 baseRate = InterestRateModel(market.interestRateModel)
            .getBorrowRate(market.totalDeposits, market.totalBorrows);
        return _applyVeREYDiscount(user, baseRate);
    }

    /// @notice 获取 rToken 兑换率
    function getExchangeRate(address asset) external view returns (uint256) {
        return _exchangeRate(asset);
    }

    function getMarketCount() external view returns (uint256) {
        return marketAssets.length;
    }

    // ============ 内部函数 ============

    /// @dev 计算 rToken 兑换率: 1 rToken = ? underlying
    function _exchangeRate(address asset) internal view returns (uint256) {
        Market memory market = markets[asset];
        uint256 totalRToken = IERC20(market.rToken).totalSupply();
        if (totalRToken == 0) return PRECISION; // 初始 1:1
        return ((market.totalDeposits + market.totalBorrows - market.totalReserves) * PRECISION) / totalRToken;
    }

    /// @dev underlying → rToken 数量
    function _underlyingToRToken(address asset, uint256 underlyingAmount) internal view returns (uint256) {
        uint256 rate = _exchangeRate(asset);
        return (underlyingAmount * PRECISION) / rate;
    }

    /// @dev rToken → underlying 数量
    function _rTokenToUnderlying(address asset, uint256 rTokenAmount) internal view returns (uint256) {
        uint256 rate = _exchangeRate(asset);
        return (rTokenAmount * rate) / PRECISION;
    }

    /// @dev 计算用户健康因子
    ///      HF = Σ(collateral_i × price_i × LTV_i) / Σ(debt_j × price_j)
    function _healthFactor(address user) internal view returns (uint256) {
        uint256 totalCollateralValue = 0;
        uint256 totalDebtValue = 0;

        uint256 length = marketAssets.length;
        for (uint256 i = 0; i < length; i++) {
            address asset = marketAssets[i];
            Market memory market = markets[asset];
            uint256 price = priceOracle.getPrice(asset);

            // 抵押品价值
            if (userCollateralEnabled[user][asset]) {
                uint256 rTokenBalance = IERC20(market.rToken).balanceOf(user);
                if (rTokenBalance > 0) {
                    uint256 underlyingValue = _rTokenToUnderlying(asset, rTokenBalance);
                    IRiskEngine.AssetConfig memory config = riskEngine.getAssetConfig(asset);
                    totalCollateralValue += (underlyingValue * price * config.ltv) / (10000 * 1e8);
                }
            }

            // 债务价值
            uint256 debt = DebtToken(market.debtToken).balanceOf(user, market.borrowIndex);
            if (debt > 0) {
                totalDebtValue += (debt * price) / 1e8;
            }
        }

        if (totalDebtValue == 0) return type(uint256).max;
        return (totalCollateralValue * PRECISION) / totalDebtValue;
    }

    /// @dev 应用 veREY 利率折扣
    ///      discount = min(veREY_balance / threshold, 0.5)
    ///      actualRate = baseRate × (1 - discount)
    function _applyVeREYDiscount(address user, uint256 baseRate) internal view returns (uint256) {
        uint256 veBalance = veREY.balanceOf(user);
        if (veBalance == 0) return baseRate;

        uint256 discountBps;
        if (veBalance >= VEREY_DISCOUNT_THRESHOLD) {
            discountBps = MAX_DISCOUNT; // 50%
        } else {
            discountBps = (veBalance * MAX_DISCOUNT) / VEREY_DISCOUNT_THRESHOLD;
        }

        return (baseRate * (10000 - discountBps)) / 10000;
    }

    // ============ 升级授权 ============
    function _authorizeUpgrade(address) internal override onlyOwner {}
}
