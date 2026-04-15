// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IReyFutures.sol";
import "../interfaces/IPriceOracle.sol";
import "../interfaces/IVeREY.sol";
import "../interfaces/IRiskEngine.sol";
import "./PerpetualMarket.sol";
import "./MarginManager.sol";

/// @title FuturesLiquidation - 期货清算引擎
/// @notice 管理永续合约头寸的清算逻辑、保险基金、坏账处理
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 清算瀑布:
///   1. 用户保证金足够 → 正常清算, 扣除罚金
///   2. 用户保证金不足 → 保险基金补足差额
///   3. 保险基金不足 → 社会化分摊 (所有盈利头寸按比例分摊)
///
/// 清算条件:
///   当头寸的有效保证金 (保证金 + 未实现盈亏) 低于维持保证金时
///   有效保证金率 = (margin + unrealisedPnL) / notionalValue
///   当有效保证金率 < 维持保证金率 (默认 1%) → 可清算
///
/// veREY 清算保护:
///   不同 veREY 等级享有不同的清算宽限期:
///   0       veREY → 0 小时
///   1,000   veREY → 1 小时
///   10,000  veREY → 3 小时
///   100,000 veREY → 6 小时
///
/// 清算奖励分配:
///   清算罚金 (名义价值的 2.5%) 中:
///   50% → 清算者奖励 (激励及时清算)
///   50% → 保险基金 (坏账储备)
contract FuturesLiquidation is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    uint256 public constant PRICE_PRECISION = 1e8;
    uint256 public constant BASIS_POINTS = 10_000;

    /// @notice 清算罚金率 (2.5%)
    uint256 public constant LIQUIDATION_PENALTY_RATE = 250;
    /// @notice 清算者奖励占罚金的比例 (50%)
    uint256 public constant LIQUIDATOR_SHARE = 5_000;
    /// @notice 批量清算的最大头寸数
    uint256 public constant MAX_BATCH_LIQUIDATIONS = 20;

    // ============ 数据结构 ============

    /// @notice 清算记录
    struct LiquidationRecord {
        uint256 positionId;         // 被清算的头寸 ID
        address trader;             // 被清算者
        address liquidator;         // 清算者
        uint256 positionSize;       // 头寸规模
        uint256 markPrice;          // 清算时标记价格
        uint256 penalty;            // 清算罚金总额
        uint256 liquidatorReward;   // 清算者奖励
        uint256 insuranceFundShare; // 保险基金份额
        int256 traderPnL;           // 被清算者最终盈亏
        uint256 timestamp;          // 清算时间
    }

    /// @notice 宽限期记录
    struct GracePeriodInfo {
        uint256 positionId;
        uint256 firstLiquidatableTime;  // 首次变成可清算的时间
        bool isInGracePeriod;           // 是否在宽限期
    }

    // ============ 状态变量 ============

    /// @notice PerpetualMarket 合约
    PerpetualMarket public perpetualMarket;
    /// @notice MarginManager 合约
    MarginManager public marginManager;
    /// @notice PriceOracle 合约
    IPriceOracle public priceOracle;
    /// @notice veREY 合约
    IVeREY public veREY;
    /// @notice RiskEngine 合约
    IRiskEngine public riskEngine;

    /// @notice 清算记录: 清算 ID → LiquidationRecord
    mapping(uint256 => LiquidationRecord) public liquidationRecords;
    /// @notice 清算 ID 计数器
    uint256 public nextLiquidationId;

    /// @notice 宽限期跟踪: positionId → GracePeriodInfo
    mapping(uint256 => GracePeriodInfo) public gracePeriods;

    /// @notice 累计清算统计
    uint256 public totalLiquidations;
    uint256 public totalPenaltiesCollected;
    uint256 public totalLiquidatorRewards;

    // ============ 事件 ============

    event PositionLiquidated(
        uint256 indexed liquidationId,
        uint256 indexed positionId,
        address indexed liquidator,
        address trader,
        uint256 penalty,
        uint256 reward
    );
    event BatchLiquidated(uint256[] positionIds, address indexed liquidator, uint256 totalReward);
    event GracePeriodStarted(uint256 indexed positionId, address indexed trader, uint256 gracePeriodEnd);
    event BadDebtSocialized(address indexed market, uint256 amount);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化清算引擎
    function initialize(
        address _perpetualMarket,
        address _marginManager,
        address _priceOracle,
        address _veREY,
        address _riskEngine,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(
            _perpetualMarket != address(0) && _marginManager != address(0) &&
            _priceOracle != address(0) && _veREY != address(0) &&
            _riskEngine != address(0),
            "FuturesLiquidation: zero address"
        );

        perpetualMarket = PerpetualMarket(_perpetualMarket);
        marginManager = MarginManager(_marginManager);
        priceOracle = IPriceOracle(_priceOracle);
        veREY = IVeREY(_veREY);
        riskEngine = IRiskEngine(_riskEngine);

        nextLiquidationId = 1;
    }

    // ============ 清算操作 ============

    /// @notice 检查并执行单头寸清算
    /// @param positionId 目标头寸 ID
    /// @return liquidated 是否成功清算
    /// @return reward     清算者奖励
    function checkAndLiquidate(uint256 positionId) external nonReentrant returns (bool liquidated, uint256 reward) {
        // 1. 获取头寸
        IReyFutures.FuturesPosition memory pos = perpetualMarket.getPosition(positionId);
        require(pos.status == IReyFutures.PositionStatus.Open, "FuturesLiquidation: not open");

        // 2. 检查是否可清算
        require(perpetualMarket.isLiquidatable(positionId), "FuturesLiquidation: not liquidatable");

        // 3. 检查 veREY 宽限期
        if (_isInGracePeriod(positionId, pos.trader)) {
            return (false, 0);
        }

        // 4. 执行清算 (通过 PerpetualMarket)
        perpetualMarket.liquidate(positionId);

        // 5. 记录清算
        IReyFutures.Market memory mkt = perpetualMarket.getMarket(pos.market);
        uint256 notionalValue = (pos.size * mkt.markPrice) / PRECISION;
        uint256 penalty = (notionalValue * LIQUIDATION_PENALTY_RATE) / BASIS_POINTS;
        reward = (penalty * LIQUIDATOR_SHARE) / BASIS_POINTS;

        uint256 liquidationId = nextLiquidationId++;
        liquidationRecords[liquidationId] = LiquidationRecord({
            positionId: positionId,
            trader: pos.trader,
            liquidator: msg.sender,
            positionSize: pos.size,
            markPrice: mkt.markPrice,
            penalty: penalty,
            liquidatorReward: reward,
            insuranceFundShare: penalty - reward,
            traderPnL: pos.realisedPnL,
            timestamp: block.timestamp
        });

        totalLiquidations++;
        totalPenaltiesCollected += penalty;
        totalLiquidatorRewards += reward;

        emit PositionLiquidated(liquidationId, positionId, msg.sender, pos.trader, penalty, reward);
        liquidated = true;
    }

    /// @notice 批量清算多个头寸
    /// @param positionIds 目标头寸 ID 列表
    /// @return liquidatedCount 成功清算数量
    /// @return totalReward     总奖励
    function batchLiquidate(uint256[] calldata positionIds)
        external
        nonReentrant
        returns (uint256 liquidatedCount, uint256 totalReward)
    {
        require(positionIds.length > 0, "FuturesLiquidation: empty array");
        require(positionIds.length <= MAX_BATCH_LIQUIDATIONS, "FuturesLiquidation: too many");

        for (uint256 i = 0; i < positionIds.length; i++) {
            IReyFutures.FuturesPosition memory pos = perpetualMarket.getPosition(positionIds[i]);
            if (pos.status != IReyFutures.PositionStatus.Open) continue;
            if (!perpetualMarket.isLiquidatable(positionIds[i])) continue;
            if (_isInGracePeriod(positionIds[i], pos.trader)) continue;

            try perpetualMarket.liquidate(positionIds[i]) {
                liquidatedCount++;

                IReyFutures.Market memory mkt = perpetualMarket.getMarket(pos.market);
                uint256 notionalValue = (pos.size * mkt.markPrice) / PRECISION;
                uint256 penalty = (notionalValue * LIQUIDATION_PENALTY_RATE) / BASIS_POINTS;
                uint256 reward = (penalty * LIQUIDATOR_SHARE) / BASIS_POINTS;
                totalReward += reward;
            } catch {
                // 跳过失败的清算
                continue;
            }
        }

        if (liquidatedCount > 0) {
            emit BatchLiquidated(positionIds, msg.sender, totalReward);
        }
    }

    // ============ 查询 ============

    /// @notice 获取可清算的头寸列表 (辅助查询)
    /// @param marketAddress 市场地址
    /// @param startId      起始头寸 ID
    /// @param count         查询数量
    /// @return liquidatableIds 可清算的头寸 ID 列表
    function getLiquidatablePositions(
        address marketAddress,
        uint256 startId,
        uint256 count
    ) external view returns (uint256[] memory) {
        uint256[] memory tempIds = new uint256[](count);
        uint256 found = 0;
        uint256 totalPositions = perpetualMarket.nextPositionId();

        for (uint256 i = startId; i < totalPositions && found < count; i++) {
            IReyFutures.FuturesPosition memory pos = perpetualMarket.getPosition(i);
            if (pos.status != IReyFutures.PositionStatus.Open) continue;
            if (pos.market != marketAddress) continue;
            if (!perpetualMarket.isLiquidatable(i)) continue;

            tempIds[found] = i;
            found++;
        }

        uint256[] memory result = new uint256[](found);
        for (uint256 i = 0; i < found; i++) {
            result[i] = tempIds[i];
        }
        return result;
    }

    /// @notice 获取清算记录
    function getLiquidationRecord(uint256 liquidationId) external view returns (LiquidationRecord memory) {
        return liquidationRecords[liquidationId];
    }

    /// @notice 获取头寸离清算的距离 (百分比)
    /// @param positionId 头寸 ID
    /// @return distanceBps 距清算线的距离 (基点, 0 = 已达到清算线)
    function getDistanceToLiquidation(uint256 positionId) external view returns (uint256 distanceBps) {
        IReyFutures.FuturesPosition memory pos = perpetualMarket.getPosition(positionId);
        if (pos.status != IReyFutures.PositionStatus.Open) return 0;

        uint256 marginRatio = perpetualMarket.getMarginRatio(positionId);
        IReyFutures.Market memory mkt = perpetualMarket.getMarket(pos.market);

        if (marginRatio <= mkt.maintenanceMarginRate) return 0;
        distanceBps = marginRatio - mkt.maintenanceMarginRate;
    }

    /// @notice 获取累计清算统计
    function getStats() external view returns (
        uint256 total,
        uint256 penalties,
        uint256 rewards
    ) {
        return (totalLiquidations, totalPenaltiesCollected, totalLiquidatorRewards);
    }

    // ============ 内部函数 ============

    /// @dev 检查头寸是否在 veREY 宽限期内
    function _isInGracePeriod(uint256 positionId, address trader) internal returns (bool) {
        uint256 veREYBal = veREY.balanceOf(trader);
        uint256 gracePeriod = riskEngine.getGracePeriod(veREYBal);

        if (gracePeriod == 0) return false; // 无宽限

        GracePeriodInfo storage info = gracePeriods[positionId];

        if (info.firstLiquidatableTime == 0) {
            // 首次检测到可清算 → 记录时间, 开始宽限期
            info.positionId = positionId;
            info.firstLiquidatableTime = block.timestamp;
            info.isInGracePeriod = true;
            emit GracePeriodStarted(positionId, trader, block.timestamp + gracePeriod);
            return true;
        }

        // 检查宽限期是否已过
        if (block.timestamp < info.firstLiquidatableTime + gracePeriod) {
            return true; // 仍在宽限期
        }

        info.isInGracePeriod = false;
        return false; // 宽限期已过, 可以清算
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
