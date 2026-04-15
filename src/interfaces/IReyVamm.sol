// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IReyVamm - 虚拟 AMM 杠杆接口
/// @notice 基于虚拟 AMM (x × y = k) 曲线的杠杆做多/做空交易
/// @dev Phase 3b 实现 — 杠杆模块扩展
///
/// 与传统循环杠杆 (LeverageEngine) 的区别:
///   LeverageEngine: 通过实际借贷 + DEX swap 循环实现杠杆
///   VammLeverage:   通过虚拟 AMM 曲线做多/做空，无需实际流动性
///
/// 虚拟 AMM 核心原理:
///   没有真实的流动性提供者
///   使用 x × y = k 恒定乘积公式进行虚拟定价
///   交易者的盈亏来源于其他交易者的对手方
///
/// 资金费率:
///   VAMM 标记价格 vs 外部预言机指数价格
///   偏差 → 资金费率 → 多空互相支付
///   每 8 小时结算一次
///
/// 联动设计:
///   LeverageTiers → veREY 等级限制杠杆倍数
///   PriceOracle   → 外部指数价格 (资金费率锚定)
///   veREY         → 杠杆权限 + 清算宽限期
///   FundingRate   → 资金费率计算模型
interface IReyVamm {
    // ============ 枚举 ============

    /// @notice 头寸方向
    enum Side {
        Long,   // 做多: 预期价格上涨, 虚拟买入 vBase
        Short   // 做空: 预期价格下跌, 虚拟卖出 vBase
    }

    /// @notice 头寸状态
    enum VammPositionStatus {
        Open,       // 持仓中
        Closed,     // 已平仓
        Liquidated  // 已清算
    }

    // ============ 数据结构 ============

    /// @notice VAMM 杠杆头寸
    struct VammPosition {
        uint256 positionId;         // 唯一 ID
        address trader;             // 交易者
        address market;             // 市场标的 (如 WETH)
        Side side;                  // Long / Short
        uint256 size;               // 头寸规模 (vBase 数量, 18位精度)
        uint256 entryPrice;         // 开仓均价 (8位精度)
        uint256 margin;             // 当前保证金 (计价资产, 如 USDC)
        address marginAsset;        // 保证金资产
        uint256 leverage;           // 杠杆倍数 (1e18 精度)
        int256 realisedPnL;         // 已实现盈亏
        int256 accFundingPerSize;   // 开仓时累计资金费率快照
        uint256 openTime;           // 开仓时间
        VammPositionStatus status;  // 头寸状态
    }

    /// @notice VAMM 市场
    struct VammMarket {
        address baseAsset;          // 标的资产 (如 WETH)
        address quoteAsset;         // 计价资产 (如 USDC)
        uint256 vBaseReserve;       // 虚拟 Base 储备
        uint256 vQuoteReserve;      // 虚拟 Quote 储备
        uint256 k;                  // 恒定乘积 k = vBase × vQuote
        uint256 markPrice;          // 标记价格 (8位精度)
        uint256 indexPrice;         // 外部指数价格 (8位精度)
        uint256 longOpenInterest;   // 多头未平仓量
        uint256 shortOpenInterest;  // 空头未平仓量
        int256 fundingRate;         // 当前资金费率 (1e18 精度)
        int256 accFundingPerSize;   // 累计资金费率/单位头寸
        uint256 lastFundingTime;    // 上次资金费率结算时间
        uint256 maxLeverage;        // 市场基础杠杆上限
        uint256 maintenanceMarginRate; // 维持保证金率 (基点)
        bool isActive;              // 市场是否激活
    }

    // ============ 写入操作 ============

    /// @notice 开仓
    /// @param market       标的资产地址
    /// @param marginAsset  保证金资产
    /// @param marginAmount 保证金数量
    /// @param side         做多/做空
    /// @param leverage     杠杆倍数 (1e18 精度)
    /// @return positionId  头寸 ID
    function openPosition(
        address market,
        address marginAsset,
        uint256 marginAmount,
        Side side,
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

    /// @notice 清算不健康头寸
    /// @param positionId 目标头寸 ID
    function liquidate(uint256 positionId) external;

    /// @notice 结算资金费率 (每8小时, 任何人可调用)
    /// @param market 标的资产地址
    function settleFundingRate(address market) external;

    // ============ 查询操作 ============

    /// @notice 获取头寸详情
    function getPosition(uint256 positionId) external view returns (VammPosition memory);

    /// @notice 获取用户所有头寸 ID
    function getUserPositions(address user) external view returns (uint256[] memory);

    /// @notice 获取市场信息
    function getMarket(address baseAsset) external view returns (VammMarket memory);

    /// @notice 获取头寸的未实现盈亏
    function getUnrealisedPnL(uint256 positionId) external view returns (int256);

    /// @notice 获取头寸的有效保证金率
    function getMarginRatio(uint256 positionId) external view returns (uint256);

    /// @notice 检查头寸是否可被清算
    function isLiquidatable(uint256 positionId) external view returns (bool);
}
