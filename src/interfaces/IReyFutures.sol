// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IReyFutures - 永续期货接口
/// @notice 永续合约 + 资金费率 + 协议内流动性
/// @dev Phase 4 实现
///
/// 永续合约 (无到期日)
/// 资金费率机制维持合约价格与现货价格锚定
/// 最大杠杆 20x (受 veREY 等级限制)
///
/// 联动设计:
///   ReySwap TWAP → 现货指数价格
///   rToken       → 保证金 (生息保证金!)
///   LP Token     → 保证金
///   ReyVault     → Delta 对冲
///   ReyOptions   → 组合产品
///   ReyLeverage  → 杠杆执行
///   veREY        → 杠杆上限
///   清算罚金     → 保险基金
interface IReyFutures {
    // ============ 枚举 ============

    /// @notice 头寸方向
    enum Side {
        Long,   // 做多: 预期价格上涨
        Short   // 做空: 预期价格下跌
    }

    /// @notice 头寸状态
    enum PositionStatus {
        Open,       // 持仓中
        Closed,     // 已平仓
        Liquidated  // 已清算
    }

    // ============ 数据结构 ============

    /// @notice 永续合约头寸
    struct FuturesPosition {
        uint256 positionId;         // 唯一 ID
        address trader;             // 交易者
        address market;             // 市场标的 (如 ETH)
        Side side;                  // Long / Short
        uint256 size;               // 头寸规模 (标的数量, 18位精度)
        uint256 entryPrice;         // 开仓均价 (8位精度)
        uint256 margin;             // 当前保证金 (计价资产)
        address marginAsset;        // 保证金资产 (支持 rToken)
        uint256 leverage;           // 杠杆倍数 (1e18 精度)
        int256 realisedPnL;         // 已实现盈亏
        int256 accFundingPerSize;   // 开仓时累计资金费率快照
        uint256 openTime;           // 开仓时间
        PositionStatus status;      // 头寸状态
    }

    /// @notice 市场信息
    struct Market {
        address baseAsset;          // 标的资产 (如 WETH)
        address quoteAsset;         // 计价资产 (如 USDC)
        uint256 indexPrice;         // 现货指数价格 (8位精度)
        uint256 markPrice;          // 标记价格 (8位精度)
        uint256 longOpenInterest;   // 多头未平仓
        uint256 shortOpenInterest;  // 空头未平仓
        int256 fundingRate;         // 当前资金费率 (1e18 精度)
        int256 accFundingPerSize;   // 累计资金费率/单位头寸
        uint256 lastFundingTime;    // 上次资金费率结算时间
        uint256 maxLeverage;        // 最大杠杆 (受限于 veREY 等级)
        uint256 maintenanceMarginRate; // 维持保证金率 (基点)
        bool isActive;              // 市场是否激活
    }

    // ============ 写入操作 ============

    /// @notice 开仓
    /// @param market       标的资产地址
    /// @param marginAsset  保证金资产 (支持原始资产或 rToken)
    /// @param marginAmount 保证金数量
    /// @param side         做多/做空
    /// @param size         头寸规模 (标的资产数量)
    /// @param leverage     杠杆倍数 (1e18 精度)
    /// @return positionId  头寸 ID
    function openPosition(
        address market,
        address marginAsset,
        uint256 marginAmount,
        Side side,
        uint256 size,
        uint256 leverage
    ) external returns (uint256 positionId);

    /// @notice 平仓
    /// @param positionId 头寸 ID
    /// @return pnl 盈亏 (可能为负)
    function closePosition(uint256 positionId) external returns (int256 pnl);

    /// @notice 追加保证金
    /// @param positionId 头寸 ID
    /// @param amount 追加数量
    function addMargin(uint256 positionId, uint256 amount) external;

    /// @notice 减少保证金 (不能低于维持保证金)
    /// @param positionId 头寸 ID
    /// @param amount 减少数量
    function removeMargin(uint256 positionId, uint256 amount) external;

    /// @notice 结算资金费率 (每8小时, 任何人可调用)
    /// @param market 标的资产地址
    function settleFundingRate(address market) external;

    // ============ 查询操作 ============

    /// @notice 获取头寸详情
    function getPosition(uint256 positionId) external view returns (FuturesPosition memory);

    /// @notice 获取用户所有头寸 ID
    function getUserPositions(address user) external view returns (uint256[] memory);

    /// @notice 获取市场信息
    function getMarket(address baseAsset) external view returns (Market memory);

    /// @notice 获取头寸的未实现盈亏
    function getUnrealisedPnL(uint256 positionId) external view returns (int256);

    /// @notice 获取头寸的有效保证金率
    function getMarginRatio(uint256 positionId) external view returns (uint256);

    /// @notice 检查头寸是否可被清算
    function isLiquidatable(uint256 positionId) external view returns (bool);
}
