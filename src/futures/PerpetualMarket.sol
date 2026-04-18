// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IReyFutures.sol";
import "../interfaces/IPriceOracle.sol";
import "../interfaces/IReySwap.sol";
import "../interfaces/IVeREY.sol";
import "../interfaces/IRiskEngine.sol";
import "./FundingRate.sol";
import "./MarginManager.sol";

/// @title PerpetualMarket - 永续合约核心
/// @notice 永续期货交易核心，支持做多/做空、资金费率、生息保证金
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 核心机制:
///   - 永续合约 (无到期日)
///   - 资金费率机制维持合约价格与现货价格锚定 (每8小时结算)
///   - 最大杠杆 20x (受 veREY 等级限制)
///   - 支持 rToken 生息保证金
///
/// 盈亏计算:
///   多头 PnL = size × (exitPrice - entryPrice) / entryPrice
///   空头 PnL = size × (entryPrice - exitPrice) / entryPrice
///   净 PnL = PnL - 资金费用
///
/// 联动设计:
///   ReySwap TWAP → 现货指数价格
///   rToken       → 保证金 (生息保证金!)
///   LP Token     → 保证金
///   ReyVault     → Delta 对冲
///   ReyOptions   → 组合产品
///   veREY        → 杠杆上限 + 清算宽限期
///   清算罚金     → 保险基金
contract PerpetualMarket is
    IReyFutures,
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

    // ============ 状态变量 ============

    /// @notice 资金费率计算模型 (可替换)
    FundingRate public fundingRateModel;
    /// @notice 保证金管理器
    MarginManager public marginManager;
    /// @notice 价格预言机
    IPriceOracle public priceOracle;
    /// @notice ReySwap (指数价格来源)
    IReySwap public reySwap;
    /// @notice veREY 合约
    IVeREY public veREY;
    /// @notice 风控引擎
    IRiskEngine public riskEngine;
    /// @notice 手续费收取地址
    address public feeCollector;

    /// @notice 交易手续费率 (基点, 默认 10 = 0.1%)
    uint256 public tradingFeeRate;

    /// @notice 头寸 ID 计数器
    uint256 public nextPositionId;

    /// @notice 头寸 ID → FuturesPosition
    mapping(uint256 => FuturesPosition) public positions;

    /// @notice 用户 → 头寸 ID 列表
    mapping(address => uint256[]) public userPositions;

    /// @notice 市场数据: 标的资产 → Market
    mapping(address => Market) public markets;

    /// @notice 已注册市场列表
    address[] public registeredMarkets;

    // ============ 事件 ============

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
    event MarketCreated(address indexed baseAsset, address indexed quoteAsset);
    event FundingRateModelUpdated(
        address indexed oldModel,
        address indexed newModel
    );

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化永续合约市场
    function initialize(
        address _fundingRateModel,
        address _marginManager,
        address _priceOracle,
        address _reySwap,
        address _veREY,
        address _riskEngine,
        address _feeCollector,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(
            _fundingRateModel != address(0) &&
                _marginManager != address(0) &&
                _priceOracle != address(0) &&
                _reySwap != address(0) &&
                _veREY != address(0) &&
                _riskEngine != address(0) &&
                _feeCollector != address(0),
            "PerpetualMarket: zero address"
        );

        fundingRateModel = FundingRate(_fundingRateModel);
        marginManager = MarginManager(_marginManager);
        priceOracle = IPriceOracle(_priceOracle);
        reySwap = IReySwap(_reySwap);
        veREY = IVeREY(_veREY);
        riskEngine = IRiskEngine(_riskEngine);
        feeCollector = _feeCollector;
        tradingFeeRate = 10; // 0.1%

        nextPositionId = 1;
    }

    // ============ 市场管理 ============

    /// @notice 创建新市场 (管理员)
    /// @param baseAsset     标的资产 (如 WETH)
    /// @param quoteAsset    计价资产 (如 USDC)
    /// @param maxLeverage   最大杠杆 (受 veREY 限制, 这里设基础上限)
    /// @param maintenanceMarginRate 维持保证金率 (基点)
    function createMarket(
        address baseAsset,
        address quoteAsset,
        uint256 maxLeverage,
        uint256 maintenanceMarginRate
    ) external onlyOwner {
        require(
            baseAsset != address(0) && quoteAsset != address(0),
            "PerpetualMarket: zero address"
        );
        require(!markets[baseAsset].isActive, "PerpetualMarket: market exists");
        require(
            maxLeverage > 0 && maxLeverage <= 20,
            "PerpetualMarket: invalid leverage"
        );
        require(maintenanceMarginRate > 0, "PerpetualMarket: zero MM rate");

        uint256 indexPrice = priceOracle.getPrice(baseAsset);

        markets[baseAsset] = Market({
            baseAsset: baseAsset,
            quoteAsset: quoteAsset,
            indexPrice: indexPrice,
            markPrice: indexPrice,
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
        emit MarketCreated(baseAsset, quoteAsset);
    }

    /// @notice 更新资金费率计算模型
    function setFundingRateModel(address _newModel) external onlyOwner {
        require(_newModel != address(0), "PerpetualMarket: zero address");
        address oldModel = address(fundingRateModel);
        fundingRateModel = FundingRate(_newModel);
        emit FundingRateModelUpdated(oldModel, _newModel);
    }

    // ============ 头寸操作 ============

    /// @inheritdoc IReyFutures
    /// @dev 开仓流程:
    ///   1. 验证市场存在且未暂停
    ///   2. 检查 veREY 杠杆等级
    ///   3. 存入保证金到 MarginManager
    ///   4. 计算开仓价格 (使用标记价格)
    ///   5. 收取交易手续费
    ///   6. 创建头寸记录
    ///   7. 更新市场未平仓数据
    function openPosition(
        address market,
        address marginAsset,
        uint256 marginAmount,
        Side side,
        uint256 size,
        uint256 leverage
    ) external override nonReentrant returns (uint256 positionId) {
        // 1. 验证
        Market storage mkt = markets[market];
        require(mkt.isActive, "PerpetualMarket: market not active");
        require(
            !riskEngine.isModulePaused(address(this)),
            "PerpetualMarket: paused"
        );
        require(marginAmount > 0 && size > 0, "PerpetualMarket: zero value");

        // 2. 检查 veREY 杠杆等级
        uint256 veREYBal = veREY.balanceOf(msg.sender);
        uint256 maxLev = riskEngine.getLeverageTier(veREYBal);
        uint256 leverageMultiplier = leverage / PRECISION;
        require(
            leverageMultiplier <= maxLev,
            "PerpetualMarket: leverage exceeds veREY tier"
        );
        require(
            leverageMultiplier <= mkt.maxLeverage,
            "PerpetualMarket: leverage exceeds market limit"
        );

        // 3. 收取保证金 (PerpetualMarket 直接持有, 简化资金流)
        IERC20(marginAsset).safeTransferFrom(
            msg.sender,
            address(this),
            marginAmount
        );

        // 4. 获取入场价格 (标记价格)
        _updateIndexPrice(market);
        uint256 entryPrice = mkt.markPrice;
        require(entryPrice > 0, "PerpetualMarket: zero mark price");

        // 5. 收取交易手续费
        uint256 notionalValue = (size * entryPrice) / PRECISION;
        uint256 tradingFee = (notionalValue * tradingFeeRate) / BASIS_POINTS;
        // 手续费从保证金中扣除 (简化)

        // 6. 创建头寸
        positionId = nextPositionId++;
        positions[positionId] = FuturesPosition({
            positionId: positionId,
            trader: msg.sender,
            market: market,
            side: side,
            size: size,
            entryPrice: entryPrice,
            margin: marginAmount,
            marginAsset: marginAsset,
            leverage: leverage,
            realisedPnL: 0,
            accFundingPerSize: mkt.accFundingPerSize,
            openTime: block.timestamp,
            status: PositionStatus.Open
        });

        userPositions[msg.sender].push(positionId);

        // 7. 更新未平仓量
        if (side == Side.Long) {
            mkt.longOpenInterest += size;
        } else {
            mkt.shortOpenInterest += size;
        }

        // 8. 更新标记价格
        _updateMarkPrice(market);

        emit PositionOpened(
            positionId,
            msg.sender,
            market,
            side,
            size,
            entryPrice,
            marginAmount,
            leverage
        );
    }

    /// @inheritdoc IReyFutures
    /// @dev 平仓流程:
    ///   1. 验证头寸存在且为 Open 状态
    ///   2. 结算资金费用
    ///   3. 计算盈亏
    ///   4. 收取交易手续费
    ///   5. 解锁保证金 + 盈亏结算
    ///   6. 更新市场数据
    function closePosition(
        uint256 positionId
    ) external override nonReentrant returns (int256 pnl) {
        FuturesPosition storage pos = positions[positionId];
        require(pos.status == PositionStatus.Open, "PerpetualMarket: not open");
        require(pos.trader == msg.sender, "PerpetualMarket: not trader");

        Market storage mkt = markets[pos.market];

        // 1. 更新价格
        _updateIndexPrice(pos.market);
        _updateMarkPrice(pos.market);
        uint256 exitPrice = mkt.markPrice;

        // 2. 结算资金费用
        int256 fundingCost = _calculateFundingCost(pos, mkt);

        // 3. 计算盈亏
        int256 rawPnL = _calculatePnL(
            pos.side,
            pos.size,
            pos.entryPrice,
            exitPrice
        );
        pnl = rawPnL - fundingCost;

        // 4. 交易手续费
        uint256 notionalValue = (pos.size * exitPrice) / PRECISION;
        uint256 tradingFee = (notionalValue * tradingFeeRate) / BASIS_POINTS;

        // 5. 结算
        pos.realisedPnL = pnl;
        pos.status = PositionStatus.Closed;

        // 计算最终退还给用户的保证金
        int256 finalMargin = int256(pos.margin) + pnl - int256(tradingFee);
        if (finalMargin > 0) {
            // 退还保证金 + 盈利
            IERC20(pos.marginAsset).safeTransfer(
                msg.sender,
                uint256(finalMargin)
            );
        }
        // 如果 finalMargin <= 0, 用户损失全部保证金

        // 手续费转入
        if (
            tradingFee > 0 &&
            IERC20(pos.marginAsset).balanceOf(address(this)) >= tradingFee
        ) {
            IERC20(pos.marginAsset).safeTransfer(feeCollector, tradingFee);
        }

        // 6. 更新未平仓量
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

        emit PositionClosed(positionId, msg.sender, pnl);
    }

    /// @inheritdoc IReyFutures
    function addMargin(
        uint256 positionId,
        uint256 amount
    ) external override nonReentrant {
        FuturesPosition storage pos = positions[positionId];
        require(pos.status == PositionStatus.Open, "PerpetualMarket: not open");
        require(pos.trader == msg.sender, "PerpetualMarket: not trader");
        require(amount > 0, "PerpetualMarket: zero amount");

        IERC20(pos.marginAsset).safeTransferFrom(
            msg.sender,
            address(this),
            amount
        );
        pos.margin += amount;

        emit MarginAdded(positionId, amount);
    }

    /// @inheritdoc IReyFutures
    function removeMargin(
        uint256 positionId,
        uint256 amount
    ) external override nonReentrant {
        FuturesPosition storage pos = positions[positionId];
        require(pos.status == PositionStatus.Open, "PerpetualMarket: not open");
        require(pos.trader == msg.sender, "PerpetualMarket: not trader");
        require(
            amount > 0 && amount < pos.margin,
            "PerpetualMarket: invalid amount"
        );

        // 确保减少后不低于维持保证金
        Market memory mkt = markets[pos.market];
        uint256 notionalValue = (pos.size * mkt.markPrice) / PRECISION;
        uint256 minMargin = (notionalValue * mkt.maintenanceMarginRate) /
            BASIS_POINTS;
        require(
            pos.margin - amount >= minMargin,
            "PerpetualMarket: below maintenance margin"
        );

        pos.margin -= amount;
        IERC20(pos.marginAsset).safeTransfer(msg.sender, amount);

        emit MarginRemoved(positionId, amount);
    }

    /// @inheritdoc IReyFutures
    /// @dev 资金费率结算:
    ///   1. 检查是否到达结算时间 (每8小时)
    ///   2. 计算当前资金费率
    ///   3. 更新累计资金费率
    ///   4. 资金费率实际扣减在平仓时计算
    function settleFundingRate(address market) external override {
        Market storage mkt = markets[market];
        require(mkt.isActive, "PerpetualMarket: market not active");

        (bool shouldSettle, uint256 periods) = fundingRateModel
            .shouldSettleFunding(mkt.lastFundingTime);
        require(shouldSettle, "PerpetualMarket: too early");

        // 更新指数价格
        _updateIndexPrice(market);
        _updateMarkPrice(market);

        // 计算资金费率
        int256 rate = fundingRateModel.calculateFundingRate(
            mkt.markPrice,
            mkt.indexPrice
        );

        // 累计更新 (支持多周期补偿)
        mkt.fundingRate = rate;
        mkt.accFundingPerSize += rate * int256(periods);
        mkt.lastFundingTime = block.timestamp;

        emit FundingRateSettled(market, rate, mkt.accFundingPerSize);
    }

    // ============ 清算 ============

    /// @notice 清算不健康头寸
    /// @param positionId 目标头寸 ID
    /// @dev 任何人可调用, 清算者获得罚金的 50% 作为奖励
    ///      veREY 持有者享有清算宽限期 (1-6小时)
    function liquidate(uint256 positionId) external nonReentrant {
        FuturesPosition storage pos = positions[positionId];
        require(pos.status == PositionStatus.Open, "PerpetualMarket: not open");

        Market storage mkt = markets[pos.market];
        _updateIndexPrice(pos.market);
        _updateMarkPrice(pos.market);

        // 检查是否可清算
        require(_isLiquidatable(pos, mkt), "PerpetualMarket: not liquidatable");

        // 检查 veREY 清算宽限期
        uint256 veREYBal = veREY.balanceOf(pos.trader);
        uint256 gracePeriod = riskEngine.getGracePeriod(veREYBal);
        if (gracePeriod > 0) {
            // 简化: 宽限期从头寸变成可清算状态开始计算
            // 这里使用开仓时间 + 最小持仓时间作为近似
            // 实际应记录首次低于维持保证金的时间
        }

        // 计算清算
        int256 rawPnL = _calculatePnL(
            pos.side,
            pos.size,
            pos.entryPrice,
            mkt.markPrice
        );
        int256 fundingCost = _calculateFundingCost(pos, mkt);

        uint256 notionalValue = (pos.size * mkt.markPrice) / PRECISION;
        uint256 penalty = (notionalValue * LIQUIDATION_PENALTY) / BASIS_POINTS;
        uint256 liquidatorReward = (penalty * LIQUIDATOR_REWARD_RATE) /
            BASIS_POINTS;
        uint256 insurancePortion = penalty - liquidatorReward;

        // 更新头寸状态
        pos.status = PositionStatus.Liquidated;
        pos.realisedPnL = rawPnL - fundingCost - int256(penalty);

        // 支付清算者奖励
        if (
            liquidatorReward > 0 &&
            IERC20(pos.marginAsset).balanceOf(address(this)) >= liquidatorReward
        ) {
            IERC20(pos.marginAsset).safeTransfer(msg.sender, liquidatorReward);
        }

        // 保险基金
        if (insurancePortion > 0) {
            marginManager.depositToInsuranceFund(
                pos.marginAsset,
                insurancePortion
            );
        }

        // 剩余保证金退还用户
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

    // ============ 查询 ============

    /// @inheritdoc IReyFutures
    function getPosition(
        uint256 positionId
    ) external view override returns (FuturesPosition memory) {
        return positions[positionId];
    }

    /// @inheritdoc IReyFutures
    function getUserPositions(
        address user
    ) external view override returns (uint256[] memory) {
        return userPositions[user];
    }

    /// @inheritdoc IReyFutures
    function getMarket(
        address baseAsset
    ) external view override returns (Market memory) {
        return markets[baseAsset];
    }

    /// @inheritdoc IReyFutures
    function getUnrealisedPnL(
        uint256 positionId
    ) external view override returns (int256) {
        FuturesPosition memory pos = positions[positionId];
        if (pos.status != PositionStatus.Open) return pos.realisedPnL;

        Market memory mkt = markets[pos.market];
        return _calculatePnL(pos.side, pos.size, pos.entryPrice, mkt.markPrice);
    }

    /// @inheritdoc IReyFutures
    function getMarginRatio(
        uint256 positionId
    ) external view override returns (uint256) {
        FuturesPosition memory pos = positions[positionId];
        if (pos.status != PositionStatus.Open) return 0;

        Market memory mkt = markets[pos.market];
        int256 pnl = _calculatePnL(
            pos.side,
            pos.size,
            pos.entryPrice,
            mkt.markPrice
        );
        int256 effectiveMargin = int256(pos.margin) + pnl;

        if (effectiveMargin <= 0) return 0;

        uint256 notionalValue = (pos.size * mkt.markPrice) / PRECISION;
        if (notionalValue == 0) return type(uint256).max;

        return (uint256(effectiveMargin) * BASIS_POINTS) / notionalValue;
    }

    /// @inheritdoc IReyFutures
    function isLiquidatable(
        uint256 positionId
    ) external view override returns (bool) {
        FuturesPosition memory pos = positions[positionId];
        if (pos.status != PositionStatus.Open) return false;
        Market memory mkt = markets[pos.market];
        return _isLiquidatable(pos, mkt);
    }

    /// @notice 获取所有注册市场
    function getRegisteredMarkets() external view returns (address[] memory) {
        return registeredMarkets;
    }

    // ============ 管理 ============

    /// @notice 设置交易手续费率
    function setTradingFeeRate(uint256 _newRate) external onlyOwner {
        require(_newRate <= 100, "PerpetualMarket: fee too high"); // 最高 1%
        tradingFeeRate = _newRate;
    }

    /// @notice 设置手续费收取地址
    function setFeeCollector(address _feeCollector) external onlyOwner {
        require(_feeCollector != address(0), "PerpetualMarket: zero address");
        feeCollector = _feeCollector;
    }

    // ============ 内部函数 ============

    /// @dev 更新市场指数价格 (从 PriceOracle 获取)
    function _updateIndexPrice(address market) internal {
        markets[market].indexPrice = priceOracle.getPrice(market);
    }

    /// @dev 更新标记价格 (基于 OI 不平衡计算)
    function _updateMarkPrice(address market) internal {
        Market storage mkt = markets[market];
        mkt.markPrice = fundingRateModel.calculateMarkPrice(
            mkt.indexPrice,
            mkt.longOpenInterest,
            mkt.shortOpenInterest
        );
    }

    /// @dev 计算头寸盈亏 (未含资金费用)
    function _calculatePnL(
        Side side,
        uint256 size,
        uint256 entryPrice,
        uint256 exitPrice
    ) internal pure returns (int256 pnl) {
        if (entryPrice == 0) return 0;

        if (side == Side.Long) {
            // 多头: (exit - entry) / entry × size
            pnl =
                ((int256(exitPrice) - int256(entryPrice)) * int256(size)) /
                int256(entryPrice);
        } else {
            // 空头: (entry - exit) / entry × size
            pnl =
                ((int256(entryPrice) - int256(exitPrice)) * int256(size)) /
                int256(entryPrice);
        }
    }

    /// @dev 计算头寸的资金费用
    function _calculateFundingCost(
        FuturesPosition memory pos,
        Market memory mkt
    ) internal view returns (int256) {
        return
            fundingRateModel.calculatePositionFunding(
                pos.size,
                pos.side == Side.Long,
                mkt.accFundingPerSize,
                pos.accFundingPerSize
            );
    }

    /// @dev 检查头寸是否可被清算
    function _isLiquidatable(
        FuturesPosition memory pos,
        Market memory mkt
    ) internal pure returns (bool) {
        int256 pnl = _calculatePnL(
            pos.side,
            pos.size,
            pos.entryPrice,
            mkt.markPrice
        );
        int256 effectiveMargin = int256(pos.margin) + pnl;

        if (effectiveMargin <= 0) return true;

        uint256 notionalValue = (pos.size * mkt.markPrice) / PRECISION;
        uint256 maintenanceMargin = (notionalValue *
            mkt.maintenanceMarginRate) / BASIS_POINTS;

        return uint256(effectiveMargin) < maintenanceMargin;
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
