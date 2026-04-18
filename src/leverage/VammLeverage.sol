// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IReyVamm.sol";
import "../interfaces/IPriceOracle.sol";
import "../interfaces/IVeREY.sol";
import "./LeverageTiers.sol";

/// @title VammLeverage - 虚拟 AMM 杠杆合约
/// @notice 基于虚拟 AMM (x × y = k) 曲线的杠杆做多/做空交易
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// ━━━━ 核心机制 ━━━━
///
/// 虚拟 AMM (无实际流动性):
///   协议创建虚拟储备 vBaseReserve, vQuoteReserve
///   k = vBaseReserve × vQuoteReserve (恒定乘积)
///
///   做多 (虚拟买入 vBase):
///     notional = margin × leverage
///     vQuoteReserve += notional
///     vBaseReserve  = k / vQuoteReserve
///     size = 旧 vBaseReserve - 新 vBaseReserve
///     entryPrice = notional / size
///
///   做空 (虚拟卖出 vBase):
///     notional = margin × leverage
///     vQuoteReserve -= notional          ← 反向操作
///     vBaseReserve  = k / vQuoteReserve
///     size = 新 vBaseReserve - 旧 vBaseReserve
///     entryPrice = notional / size
///
/// ━━━━ 资金费率 (Funding Rate) ━━━━
///
///   每 8 小时结算一次
///   fundingRate = clamp((markPrice - indexPrice) / indexPrice, -0.1%, +0.1%)
///
///   markPrice > indexPrice (做多过多):
///     → 多头向空头支付资金费 💸
///     → 激励做空、抑制做多
///     → 标记价格回归外部市场价
///
///   markPrice < indexPrice (做空过多):
///     → 空头向多头支付资金费
///     → 激励做多、抑制做空
///
///   费用在持仓期间累积, 平仓时一次性结算
///
/// ━━━━ 联动设计 ━━━━
///
///   LeverageTiers → veREY 等级限制最大杠杆
///   PriceOracle   → 外部指数价格 (资金费率锚定)
///   veREY         → 杠杆权限
///   清算罚金      → 保险基金
contract VammLeverage is
    IReyVamm,
    UUPSUpgradeable,
    OwnableUpgradeable,
    ReentrancyGuard
{
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    uint256 public constant PRICE_PRECISION = 1e8;
    uint256 public constant BASIS_POINTS = 10_000;

    /// @notice 默认维持保证金率 (1%, 100 基点)
    uint256 public constant DEFAULT_MAINTENANCE_MARGIN = 100;
    /// @notice 清算罚金率 (2.5%, 250 基点)
    uint256 public constant LIQUIDATION_PENALTY = 250;
    /// @notice 清算者奖励 (罚金的 50%)
    uint256 public constant LIQUIDATOR_REWARD_RATE = 5_000;

    /// @notice 资金费率上限 (+0.1%)
    int256 public constant MAX_FUNDING_RATE = 0.001e18;
    /// @notice 资金费率下限 (-0.1%)
    int256 public constant MIN_FUNDING_RATE = -0.001e18;
    /// @notice 资金费率结算间隔 (8小时)
    uint256 public constant FUNDING_INTERVAL = 8 hours;

    /// @notice 交易手续费率 (基点, 默认 10 = 0.1%)
    uint256 public constant TRADING_FEE_RATE = 10;

    // ============ 状态变量 ============

    /// @notice 价格预言机
    IPriceOracle public priceOracle;
    /// @notice veREY 合约
    IVeREY public veREY;
    /// @notice 杠杆等级管理
    LeverageTiers public leverageTiers;
    /// @notice 手续费收取地址
    address public feeCollector;

    /// @notice 头寸 ID 计数器
    uint256 public nextPositionId;

    /// @notice 头寸 ID → VammPosition
    mapping(uint256 => VammPosition) public positions;
    /// @notice 用户 → 头寸 ID 列表
    mapping(address => uint256[]) public userPositions;
    /// @notice 市场数据: 标的资产 → VammMarket
    mapping(address => VammMarket) public markets;
    /// @notice 已注册市场列表
    address[] public registeredMarkets;
    /// @notice 保险基金余额
    mapping(address => uint256) public insuranceFund;

    // ============ 事件 ============

    event MarketCreated(
        address indexed baseAsset,
        address indexed quoteAsset,
        uint256 vBaseReserve,
        uint256 vQuoteReserve,
        uint256 k
    );
    event PositionOpened(
        uint256 indexed positionId,
        address indexed trader,
        address market,
        Side side,
        uint256 size,
        uint256 entryPrice,
        uint256 margin,
        uint256 leverage
    );
    event PositionClosed(
        uint256 indexed positionId,
        address indexed trader,
        int256 pnl
    );
    event PositionLiquidated(
        uint256 indexed positionId,
        address indexed trader,
        address indexed liquidator,
        uint256 penalty,
        uint256 reward
    );
    event MarginAdded(uint256 indexed positionId, uint256 amount);
    event MarginRemoved(uint256 indexed positionId, uint256 amount);
    event FundingRateSettled(
        address indexed market,
        int256 rate,
        int256 accFunding
    );

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化 VAMM 杠杆合约
    /// @param _priceOracle    价格预言机地址
    /// @param _veREY          veREY 合约地址
    /// @param _leverageTiers  杠杆等级管理地址
    /// @param _feeCollector   手续费收取地址
    /// @param _owner          合约所有者
    function initialize(
        address _priceOracle,
        address _veREY,
        address _leverageTiers,
        address _feeCollector,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(
            _priceOracle != address(0) &&
                _veREY != address(0) &&
                _leverageTiers != address(0) &&
                _feeCollector != address(0),
            "VammLeverage: zero address"
        );

        priceOracle = IPriceOracle(_priceOracle);
        veREY = IVeREY(_veREY);
        leverageTiers = LeverageTiers(_leverageTiers);
        feeCollector = _feeCollector;

        nextPositionId = 1;
    }

    // ============ 市场管理 ============

    /// @notice 创建 VAMM 市场
    /// @dev 初始化虚拟储备:
    ///      vBaseReserve  = 初始虚拟 Base 数量 (如 1000 ETH)
    ///      vQuoteReserve = vBaseReserve × indexPrice (使储备比率 = 当前市场价)
    ///      k = vBaseReserve × vQuoteReserve
    /// @param baseAsset              标的资产 (如 WETH)
    /// @param quoteAsset             计价资产 (如 USDC)
    /// @param vBaseReserve           初始虚拟 Base 储备 (18位精度)
    /// @param maxLeverage            市场基础杠杆上限
    /// @param maintenanceMarginRate  维持保证金率 (基点)
    function createMarket(
        address baseAsset,
        address quoteAsset,
        uint256 vBaseReserve,
        uint256 maxLeverage,
        uint256 maintenanceMarginRate
    ) external onlyOwner {
        require(
            baseAsset != address(0) && quoteAsset != address(0),
            "VammLeverage: zero address"
        );
        require(!markets[baseAsset].isActive, "VammLeverage: market exists");
        require(vBaseReserve > 0, "VammLeverage: zero reserve");
        require(
            maxLeverage > 0 && maxLeverage <= 20,
            "VammLeverage: invalid leverage"
        );
        require(maintenanceMarginRate > 0, "VammLeverage: zero MM rate");

        // 从预言机获取当前价格
        uint256 indexPrice = priceOracle.getPrice(baseAsset);
        require(indexPrice > 0, "VammLeverage: zero index price");

        // 计算虚拟 Quote 储备使初始标记价格 = 指数价格
        // markPrice = vQuoteReserve / vBaseReserve (以 Quote 为单位)
        // 需要换算精度: indexPrice 是 8 位, reserve 是 18 位
        uint256 vQuoteReserve = (vBaseReserve * indexPrice) / PRICE_PRECISION;
        uint256 k = vBaseReserve * vQuoteReserve;

        markets[baseAsset] = VammMarket({
            baseAsset: baseAsset,
            quoteAsset: quoteAsset,
            vBaseReserve: vBaseReserve,
            vQuoteReserve: vQuoteReserve,
            k: k,
            markPrice: indexPrice,
            indexPrice: indexPrice,
            longOpenInterest: 0,
            shortOpenInterest: 0,
            fundingRate: 0,
            accFundingPerSize: 0,
            lastFundingTime: block.timestamp,
            maxLeverage: maxLeverage,
            maintenanceMarginRate: maintenanceMarginRate,
            isActive: true
        });

        registeredMarkets.push(baseAsset);

        emit MarketCreated(
            baseAsset,
            quoteAsset,
            vBaseReserve,
            vQuoteReserve,
            k
        );
    }

    // ============ 头寸操作 ============

    /// @inheritdoc IReyVamm
    /// @dev 开仓流程:
    ///   1. 验证市场存在且激活
    ///   2. 检查 veREY 杠杆等级
    ///   3. 收取保证金
    ///   4. 在虚拟 AMM 上执行 swap (改变虚拟储备)
    ///   5. 计算头寸规模和开仓价格
    ///   6. 收取交易手续费
    ///   7. 创建头寸记录
    ///   8. 更新市场数据
    function openPosition(
        address market,
        address marginAsset,
        uint256 marginAmount,
        Side side,
        uint256 leverage
    ) external override nonReentrant returns (uint256 positionId) {
        // 1. 验证
        VammMarket storage mkt = markets[market];
        require(mkt.isActive, "VammLeverage: market not active");
        require(marginAmount > 0, "VammLeverage: zero margin");
        require(
            leverage >= PRECISION && leverage <= mkt.maxLeverage * PRECISION,
            "VammLeverage: invalid leverage"
        );

        // 2. 检查 veREY 杠杆等级
        uint256 maxLevAllowed = leverageTiers.getMaxLeverage(msg.sender);
        require(
            leverage <= maxLevAllowed,
            "VammLeverage: leverage exceeds veREY tier limit"
        );

        // 3. 收取保证金
        IERC20(marginAsset).safeTransferFrom(
            msg.sender,
            address(this),
            marginAmount
        );

        // 4. 更新指数价格
        _updateIndexPrice(market);

        // 5. 计算名义价值 = margin × leverage / PRECISION
        uint256 notional = (marginAmount * leverage) / PRECISION;

        // 6. 在 VAMM 上执行虚拟 swap
        (uint256 size, uint256 entryPrice) = _swapOnVamm(mkt, side, notional);
        require(size > 0, "VammLeverage: zero size");

        // 7. 收取交易手续费 (从保证金中扣除)
        uint256 tradingFee = (notional * TRADING_FEE_RATE) / BASIS_POINTS;
        uint256 effectiveMargin = marginAmount;
        if (tradingFee > 0 && tradingFee < effectiveMargin) {
            effectiveMargin -= tradingFee;
            // 手续费转入 feeCollector
            IERC20(marginAsset).safeTransfer(feeCollector, tradingFee);
        }

        // 8. 创建头寸
        positionId = nextPositionId++;
        positions[positionId] = VammPosition({
            positionId: positionId,
            trader: msg.sender,
            market: market,
            side: side,
            size: size,
            entryPrice: entryPrice,
            margin: effectiveMargin,
            marginAsset: marginAsset,
            leverage: leverage,
            realisedPnL: 0,
            accFundingPerSize: mkt.accFundingPerSize,
            openTime: block.timestamp,
            status: VammPositionStatus.Open
        });

        userPositions[msg.sender].push(positionId);

        // 9. 更新未平仓量
        if (side == Side.Long) {
            mkt.longOpenInterest += size;
        } else {
            mkt.shortOpenInterest += size;
        }

        // 10. 更新标记价格
        _updateMarkPrice(market);

        emit PositionOpened(
            positionId,
            msg.sender,
            market,
            side,
            size,
            entryPrice,
            effectiveMargin,
            leverage
        );
    }

    /// @inheritdoc IReyVamm
    /// @dev 平仓流程:
    ///   1. 验证头寸状态
    ///   2. 更新价格
    ///   3. 在 VAMM 上反向 swap (恢复虚拟储备)
    ///   4. 计算盈亏 = (exitPrice - entryPrice) / entryPrice × size (多头)
    ///   5. 结算资金费用
    ///   6. 收取平仓手续费
    ///   7. 退还保证金 + 盈亏
    function closePosition(
        uint256 positionId
    ) external override nonReentrant returns (int256 pnl) {
        VammPosition storage pos = positions[positionId];
        require(
            pos.status == VammPositionStatus.Open,
            "VammLeverage: not open"
        );
        require(pos.trader == msg.sender, "VammLeverage: not trader");

        VammMarket storage mkt = markets[pos.market];

        // 1. 更新价格
        _updateIndexPrice(pos.market);

        // 2. 反向 swap 关闭虚拟头寸
        uint256 exitPrice = _closeVammPosition(mkt, pos.side, pos.size);

        // 3. 计算盈亏
        int256 rawPnL = _calculatePnL(
            pos.side,
            pos.size,
            pos.entryPrice,
            exitPrice
        );

        // 4. 结算资金费用
        int256 fundingCost = _calculateFundingCost(pos, mkt);
        pnl = rawPnL - fundingCost;

        // 5. 交易手续费
        uint256 notional = (pos.size * exitPrice) / PRICE_PRECISION;
        uint256 tradingFee = (notional * TRADING_FEE_RATE) / BASIS_POINTS;

        // 6. 更新头寸状态
        pos.realisedPnL = pnl;
        pos.status = VammPositionStatus.Closed;

        // 7. 结算金额
        int256 finalMargin = int256(pos.margin) + pnl - int256(tradingFee);
        if (finalMargin > 0) {
            IERC20(pos.marginAsset).safeTransfer(
                msg.sender,
                uint256(finalMargin)
            );
        }

        // 手续费转入
        if (
            tradingFee > 0 &&
            IERC20(pos.marginAsset).balanceOf(address(this)) >= tradingFee
        ) {
            IERC20(pos.marginAsset).safeTransfer(feeCollector, tradingFee);
        }

        // 8. 更新未平仓量
        if (pos.side == Side.Long) {
            mkt.longOpenInterest = mkt.longOpenInterest > pos.size
                ? mkt.longOpenInterest - pos.size
                : 0;
        } else {
            mkt.shortOpenInterest = mkt.shortOpenInterest > pos.size
                ? mkt.shortOpenInterest - pos.size
                : 0;
        }

        // 9. 更新标记价格
        _updateMarkPrice(pos.market);

        emit PositionClosed(positionId, msg.sender, pnl);
    }

    /// @inheritdoc IReyVamm
    function addMargin(
        uint256 positionId,
        uint256 amount
    ) external override nonReentrant {
        VammPosition storage pos = positions[positionId];
        require(
            pos.status == VammPositionStatus.Open,
            "VammLeverage: not open"
        );
        require(pos.trader == msg.sender, "VammLeverage: not trader");
        require(amount > 0, "VammLeverage: zero amount");

        IERC20(pos.marginAsset).safeTransferFrom(
            msg.sender,
            address(this),
            amount
        );
        pos.margin += amount;

        emit MarginAdded(positionId, amount);
    }

    /// @inheritdoc IReyVamm
    function removeMargin(
        uint256 positionId,
        uint256 amount
    ) external override nonReentrant {
        VammPosition storage pos = positions[positionId];
        require(
            pos.status == VammPositionStatus.Open,
            "VammLeverage: not open"
        );
        require(pos.trader == msg.sender, "VammLeverage: not trader");
        require(
            amount > 0 && amount < pos.margin,
            "VammLeverage: invalid amount"
        );

        VammMarket memory mkt = markets[pos.market];

        // 确保减少后不低于维持保证金
        uint256 notional = (pos.size * mkt.markPrice) / PRICE_PRECISION;
        uint256 minMargin = (notional * mkt.maintenanceMarginRate) /
            BASIS_POINTS;
        require(
            pos.margin - amount >= minMargin,
            "VammLeverage: below maintenance margin"
        );

        pos.margin -= amount;
        IERC20(pos.marginAsset).safeTransfer(msg.sender, amount);

        emit MarginRemoved(positionId, amount);
    }

    /// @inheritdoc IReyVamm
    /// @dev 清算流程:
    ///   1. 验证头寸可被清算 (保证金率 < 维持保证金率)
    ///   2. 反向 swap 关闭虚拟头寸
    ///   3. 计算清算罚金 (名义价值 × 2.5%)
    ///   4. 清算者获得罚金的 50% 作为奖励
    ///   5. 剩余罚金进入保险基金
    ///   6. 退还用户剩余保证金 (如果有)
    function liquidate(uint256 positionId) external override nonReentrant {
        VammPosition storage pos = positions[positionId];
        require(
            pos.status == VammPositionStatus.Open,
            "VammLeverage: not open"
        );

        VammMarket storage mkt = markets[pos.market];
        _updateIndexPrice(pos.market);

        // 检查是否可清算
        require(_isLiquidatable(pos, mkt), "VammLeverage: not liquidatable");

        // 反向 swap 关闭虚拟头寸
        uint256 exitPrice = _closeVammPosition(mkt, pos.side, pos.size);

        // 计算盈亏
        int256 rawPnL = _calculatePnL(
            pos.side,
            pos.size,
            pos.entryPrice,
            exitPrice
        );
        int256 fundingCost = _calculateFundingCost(pos, mkt);

        // 清算罚金
        uint256 notional = (pos.size * mkt.markPrice) / PRICE_PRECISION;
        uint256 penalty = (notional * LIQUIDATION_PENALTY) / BASIS_POINTS;
        uint256 liquidatorReward = (penalty * LIQUIDATOR_REWARD_RATE) /
            BASIS_POINTS;
        uint256 insurancePortion = penalty - liquidatorReward;

        // 更新头寸状态
        pos.status = VammPositionStatus.Liquidated;
        pos.realisedPnL = rawPnL - fundingCost - int256(penalty);

        // 支付清算者奖励
        if (
            liquidatorReward > 0 &&
            IERC20(pos.marginAsset).balanceOf(address(this)) >= liquidatorReward
        ) {
            IERC20(pos.marginAsset).safeTransfer(msg.sender, liquidatorReward);
        }

        // 保险基金
        insuranceFund[pos.marginAsset] += insurancePortion;

        // 退还用户剩余保证金
        int256 remaining = int256(pos.margin) +
            rawPnL -
            fundingCost -
            int256(penalty);
        if (remaining > 0) {
            IERC20(pos.marginAsset).safeTransfer(
                pos.trader,
                uint256(remaining)
            );
        }

        // 更新未平仓量
        if (pos.side == Side.Long) {
            mkt.longOpenInterest = mkt.longOpenInterest > pos.size
                ? mkt.longOpenInterest - pos.size
                : 0;
        } else {
            mkt.shortOpenInterest = mkt.shortOpenInterest > pos.size
                ? mkt.shortOpenInterest - pos.size
                : 0;
        }

        _updateMarkPrice(pos.market);

        emit PositionLiquidated(
            positionId,
            pos.trader,
            msg.sender,
            penalty,
            liquidatorReward
        );
    }

    // ============ 资金费率 ============

    /// @inheritdoc IReyVamm
    /// @dev 资金费率结算:
    ///   1. 检查是否到达结算时间 (每8小时)
    ///   2. 计算当前资金费率 = (markPrice - indexPrice) / indexPrice
    ///   3. clamp 到 [-0.1%, +0.1%]
    ///   4. 更新累计资金费率 (实际扣费在平仓时计算)
    ///
    ///   示例:
    ///     markPrice = $2,100, indexPrice = $2,000
    ///     fundingRate = ($2,100 - $2,000) / $2,000 = +5%
    ///     clamp → +0.1% (上限)
    ///     多头每 8 小时支付头寸规模 × 0.1% 给空头
    function settleFundingRate(address market) external override {
        VammMarket storage mkt = markets[market];
        require(mkt.isActive, "VammLeverage: market not active");
        require(
            block.timestamp >= mkt.lastFundingTime + FUNDING_INTERVAL,
            "VammLeverage: too early"
        );

        // 更新价格
        _updateIndexPrice(market);
        _updateMarkPrice(market);

        // 计算经过的结算周期数
        uint256 elapsed = block.timestamp - mkt.lastFundingTime;
        uint256 periods = elapsed / FUNDING_INTERVAL;

        // 计算资金费率
        int256 rate = _calculateFundingRate(mkt.markPrice, mkt.indexPrice);

        // 累计更新 (支持多周期补偿)
        mkt.fundingRate = rate;
        mkt.accFundingPerSize += rate * int256(periods);
        mkt.lastFundingTime = block.timestamp;

        emit FundingRateSettled(market, rate, mkt.accFundingPerSize);
    }

    // ============ 查询 ============

    /// @inheritdoc IReyVamm
    function getPosition(
        uint256 positionId
    ) external view override returns (VammPosition memory) {
        return positions[positionId];
    }

    /// @inheritdoc IReyVamm
    function getUserPositions(
        address user
    ) external view override returns (uint256[] memory) {
        return userPositions[user];
    }

    /// @inheritdoc IReyVamm
    function getMarket(
        address baseAsset
    ) external view override returns (VammMarket memory) {
        return markets[baseAsset];
    }

    /// @inheritdoc IReyVamm
    /// @dev 使用 indexPrice (预言机价格) 计算未实现盈亏
    ///      因为 markPrice 是 VAMM 内部价格, 仅在有交易时变化
    ///      而 indexPrice 反映真实市场价格, 用于计算实际敞口盈亏
    function getUnrealisedPnL(
        uint256 positionId
    ) external view override returns (int256) {
        VammPosition memory pos = positions[positionId];
        if (pos.status != VammPositionStatus.Open) return pos.realisedPnL;

        // 使用预言机实时价格
        uint256 currentIndexPrice = priceOracle.getPrice(pos.market);
        return
            _calculatePnL(
                pos.side,
                pos.size,
                pos.entryPrice,
                currentIndexPrice
            );
    }

    /// @inheritdoc IReyVamm
    /// @dev 使用 indexPrice 计算保证金率
    function getMarginRatio(
        uint256 positionId
    ) external view override returns (uint256) {
        VammPosition memory pos = positions[positionId];
        if (pos.status != VammPositionStatus.Open) return 0;

        uint256 currentIndexPrice = priceOracle.getPrice(pos.market);
        int256 pnl = _calculatePnL(
            pos.side,
            pos.size,
            pos.entryPrice,
            currentIndexPrice
        );
        int256 effectiveMargin = int256(pos.margin) + pnl;

        if (effectiveMargin <= 0) return 0;

        uint256 notional = (pos.size * currentIndexPrice) / PRICE_PRECISION;
        if (notional == 0) return type(uint256).max;

        return (uint256(effectiveMargin) * BASIS_POINTS) / notional;
    }

    /// @inheritdoc IReyVamm
    /// @dev 使用预言机实时 indexPrice 判断是否可清算
    function isLiquidatable(
        uint256 positionId
    ) external view override returns (bool) {
        VammPosition memory pos = positions[positionId];
        if (pos.status != VammPositionStatus.Open) return false;
        VammMarket memory mkt = markets[pos.market];
        // 获取最新预言机价格用于清算判断
        mkt.indexPrice = priceOracle.getPrice(pos.market);
        return _isLiquidatable(pos, mkt);
    }

    /// @notice 获取所有注册市场
    function getRegisteredMarkets() external view returns (address[] memory) {
        return registeredMarkets;
    }

    /// @notice 获取保险基金余额
    function getInsuranceFundBalance(
        address asset
    ) external view returns (uint256) {
        return insuranceFund[asset];
    }

    // ============ 管理 ============

    /// @notice 设置手续费收取地址
    function setFeeCollector(address _feeCollector) external onlyOwner {
        require(_feeCollector != address(0), "VammLeverage: zero address");
        feeCollector = _feeCollector;
    }

    // ============ 内部函数: VAMM 核心 ============

    /// @dev 在虚拟 AMM 上执行 swap (开仓)
    /// @param mkt      市场存储引用
    /// @param side     方向 (Long = 买入 vBase, Short = 卖出 vBase)
    /// @param notional 名义价值 (quote 资产数量, 18位精度)
    /// @return size       头寸规模 (vBase 数量)
    /// @return entryPrice 开仓价格 (8位精度)
    function _swapOnVamm(
        VammMarket storage mkt,
        Side side,
        uint256 notional
    ) internal returns (uint256 size, uint256 entryPrice) {
        uint256 oldVBase = mkt.vBaseReserve;
        uint256 oldVQuote = mkt.vQuoteReserve;

        if (side == Side.Long) {
            // 做多: 虚拟买入 vBase
            // 1. 增加 vQuote (相当于 "放入" 资金)
            uint256 newVQuote = oldVQuote + notional;
            // 2. 根据 k 不变算出新 vBase
            uint256 newVBase = mkt.k / newVQuote;
            // 3. 获得的 vBase 数量 = 旧 - 新 (减少了)
            size = oldVBase - newVBase;

            mkt.vQuoteReserve = newVQuote;
            mkt.vBaseReserve = newVBase;
        } else {
            // 做空: 虚拟卖出 vBase
            // 1. 减少 vQuote (相当于 "取出" 资金)
            require(notional < oldVQuote, "VammLeverage: insufficient vQuote");
            uint256 newVQuote = oldVQuote - notional;
            // 2. 根据 k 不变算出新 vBase
            uint256 newVBase = mkt.k / newVQuote;
            // 3. 新增的 vBase 数量 = 新 - 旧 (增加了)
            size = newVBase - oldVBase;

            mkt.vQuoteReserve = newVQuote;
            mkt.vBaseReserve = newVBase;
        }

        // 开仓价格 = 名义价值 / 头寸规模 (转换为 8 位精度)
        entryPrice = (notional * PRICE_PRECISION) / size;
    }

    /// @dev 在虚拟 AMM 上反向 swap (平仓)
    /// @param mkt  市场存储引用
    /// @param side 原始头寸方向
    /// @param size 头寸规模
    /// @return exitPrice 平仓价格 (8位精度)
    function _closeVammPosition(
        VammMarket storage mkt,
        Side side,
        uint256 size
    ) internal returns (uint256 exitPrice) {
        uint256 oldVBase = mkt.vBaseReserve;
        uint256 oldVQuote = mkt.vQuoteReserve;

        if (side == Side.Long) {
            // 平多: 虚拟卖出 vBase (反向操作)
            uint256 newVBase = oldVBase + size;
            uint256 newVQuote = mkt.k / newVBase;
            uint256 quoteReceived = oldVQuote - newVQuote;

            mkt.vBaseReserve = newVBase;
            mkt.vQuoteReserve = newVQuote;

            exitPrice = (quoteReceived * PRICE_PRECISION) / size;
        } else {
            // 平空: 虚拟买入 vBase (反向操作)
            require(size < oldVBase, "VammLeverage: insufficient vBase");
            uint256 newVBase = oldVBase - size;
            uint256 newVQuote = mkt.k / newVBase;
            uint256 quotePaid = newVQuote - oldVQuote;

            mkt.vBaseReserve = newVBase;
            mkt.vQuoteReserve = newVQuote;

            exitPrice = (quotePaid * PRICE_PRECISION) / size;
        }
    }

    // ============ 内部函数: 价格 ============

    /// @dev 更新市场指数价格 (从 PriceOracle 获取)
    function _updateIndexPrice(address market) internal {
        markets[market].indexPrice = priceOracle.getPrice(market);
    }

    /// @dev 更新标记价格 (基于 VAMM 虚拟储备)
    /// @notice markPrice = vQuoteReserve / vBaseReserve (转换为 8 位精度)
    function _updateMarkPrice(address market) internal {
        VammMarket storage mkt = markets[market];
        if (mkt.vBaseReserve > 0) {
            mkt.markPrice =
                (mkt.vQuoteReserve * PRICE_PRECISION) /
                mkt.vBaseReserve;
        }
    }

    // ============ 内部函数: 盈亏与资金费率 ============

    /// @dev 计算头寸盈亏 (未含资金费用)
    /// @notice
    ///   多头 PnL = size × (exitPrice - entryPrice) / PRICE_PRECISION
    ///   空头 PnL = size × (entryPrice - exitPrice) / PRICE_PRECISION
    function _calculatePnL(
        Side side,
        uint256 size,
        uint256 entryPrice,
        uint256 exitPrice
    ) internal pure returns (int256 pnl) {
        if (entryPrice == 0) return 0;

        if (side == Side.Long) {
            pnl =
                ((int256(exitPrice) - int256(entryPrice)) * int256(size)) /
                int256(PRICE_PRECISION);
        } else {
            pnl =
                ((int256(entryPrice) - int256(exitPrice)) * int256(size)) /
                int256(PRICE_PRECISION);
        }
    }

    /// @dev 计算资金费率
    /// @notice fundingRate = clamp((markPrice - indexPrice) / indexPrice, -0.1%, +0.1%)
    function _calculateFundingRate(
        uint256 markPrice,
        uint256 indexPrice
    ) internal pure returns (int256 rate) {
        if (indexPrice == 0) return 0;

        int256 priceDiff = int256(markPrice) - int256(indexPrice);
        rate = (priceDiff * int256(PRECISION)) / int256(indexPrice);

        // clamp to [-0.1%, +0.1%]
        if (rate > MAX_FUNDING_RATE) rate = MAX_FUNDING_RATE;
        if (rate < MIN_FUNDING_RATE) rate = MIN_FUNDING_RATE;
    }

    /// @dev 计算头寸的资金费用
    /// @notice funding = size × (accFunding_now - accFunding_open) / PRECISION
    ///         多头: 正资金费率 → 支付; 空头: 正资金费率 → 收取
    function _calculateFundingCost(
        VammPosition memory pos,
        VammMarket memory mkt
    ) internal pure returns (int256 funding) {
        int256 fundingDelta = mkt.accFundingPerSize - pos.accFundingPerSize;
        funding = (int256(pos.size) * fundingDelta) / int256(PRECISION);

        // 多头: 正资金费率 → 支付; 空头: 反转
        if (pos.side == Side.Short) {
            funding = -funding;
        }
    }

    /// @dev 检查头寸是否可被清算
    /// @notice 使用 indexPrice (预言机价格) 判断:
    ///         有效保证金 = margin + PnL(基于indexPrice)
    ///         维持保证金 = notional(基于indexPrice) × 维持保证金率
    ///         有效保证金 < 维持保证金 → 可清算
    ///
    ///   为什么用 indexPrice 而不是 markPrice?
    ///     markPrice 是 VAMM 内部价格, 仅在有交易时变化
    ///     indexPrice 是预言机的真实市场价格, 持续更新
    ///     清算应基于真实市场风险, 因此用 indexPrice
    function _isLiquidatable(
        VammPosition memory pos,
        VammMarket memory mkt
    ) internal pure returns (bool) {
        // 使用 indexPrice 计算 PnL (真实市场敞口)
        int256 pnl = _calculatePnL(
            pos.side,
            pos.size,
            pos.entryPrice,
            mkt.indexPrice
        );
        int256 effectiveMargin = int256(pos.margin) + pnl;

        if (effectiveMargin <= 0) return true;

        uint256 notional = (pos.size * mkt.indexPrice) / PRICE_PRECISION;
        uint256 maintenanceMargin = (notional * mkt.maintenanceMarginRate) /
            BASIS_POINTS;

        return uint256(effectiveMargin) < maintenanceMargin;
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
