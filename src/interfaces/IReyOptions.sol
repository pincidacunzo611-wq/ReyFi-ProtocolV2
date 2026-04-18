// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IReyOptions - 期权市场接口
/// @notice 链上欧式期权 + AMM 定价 + 协议内对冲
/// @dev Phase 4 实现
///
/// 支持看涨 (Call) 和看跌 (Put) 期权
/// Black-Scholes 简化定价模型 (链上可计算)
/// 到期自动结算, 盈利通过 ReySwap 路由兑换
///
/// 联动设计:
///   ReySwap  → 价格喂价 (TWAP) + 行权执行路由
///   ReyLend  → rToken 作为期权卖方保证金
///   ReyLeverage → 杠杆头寸可购买看跌对冲
///   ReyVault → 金库激进策略使用期权增强收益
///   ReyFutures → 期权 + 期货 = 结构化产品
///   veREY    → 保费折扣 10-30%
interface IReyOptions {
    // ============ 枚举 ============

    /// @notice 期权类型: 看涨 / 看跌
    enum OptionType {
        Call,   // 看涨期权: 持有者有权以行权价买入标的
        Put     // 看跌期权: 持有者有权以行权价卖出标的
    }

    /// @notice 期权状态
    enum OptionState {
        Active,     // 活跃 (未到期)
        Exercised,  // 已行权
        Expired,    // 已过期 (未行权)
        Settled     // 已结算
    }

    // ============ 数据结构 ============

    /// @notice 期权合约
    struct Option {
        uint256 optionId;           // 唯一 ID
        OptionType optionType;      // Call / Put
        address underlying;         // 标的资产 (如 ETH)
        address quoteAsset;         // 计价资产 (如 USDC)
        uint256 strikePrice;        // 行权价 (8 位精度, 与 PriceOracle 一致)
        uint256 expiry;             // 到期时间戳
        uint256 amount;             // 标的数量
        uint256 premium;            // 已付权利金
        address buyer;              // 买方
        address writer;             // 卖方 (承保人)
        uint256 collateral;         // 卖方锁定的保证金
        OptionState state;          // 当前状态
    }

    /// @notice 期权池 (市场参数)
    struct OptionPool {
        address underlying;         // 标的资产
        address quoteAsset;         // 计价资产
        uint256 impliedVolatility;  // 隐含波动率 (1e18 精度, 0.5e18 = 50%)
        uint256 totalOpenInterest;  // 未平仓合约总量
        uint256 totalCollateral;    // 池中总保证金
        bool isActive;              // 池是否激活
    }

    // ============ 写入操作 ============

    /// @notice 购买期权
    /// @param optionType   Call 或 Put
    /// @param underlying   标的资产地址
    /// @param quoteAsset   计价资产地址
    /// @param strikePrice  行权价 (8 位精度)
    /// @param expiry       到期时间戳
    /// @param amount       标的数量
    /// @return optionId    期权合约 ID
    /// @return premium     实际支付的权利金
    function buyOption(
        OptionType optionType,
        address underlying,
        address quoteAsset,
        uint256 strikePrice,
        uint256 expiry,
        uint256 amount
    ) external returns (uint256 optionId, uint256 premium);

    /// @notice 卖出/承保期权 (锁定保证金)
    /// @param optionType   Call 或 Put
    /// @param underlying   标的资产地址
    /// @param quoteAsset   计价资产地址
    /// @param strikePrice  行权价 (8 位精度)
    /// @param expiry       到期时间戳
    /// @param amount       标的数量
    /// @param collateral   保证金数量
    /// @return optionId    期权合约 ID
    function writeOption(
        OptionType optionType,
        address underlying,
        address quoteAsset,
        uint256 strikePrice,
        uint256 expiry,
        uint256 amount,
        uint256 collateral
    ) external returns (uint256 optionId);

    /// @notice 买入已承保的期权 (匹配卖方挂单)
    /// @dev 买方支付权利金, 合约将 buyer 字段填入 msg.sender
    /// @param optionId 目标期权 ID (由 writeOption 创建, buyer == address(0))
    /// @return premium 实际支付的权利金
    function fillOption(uint256 optionId) external returns (uint256 premium);

    /// @notice 卖方撤销未成交的期权挂单
    /// @dev 仅允许 buyer == address(0) 的挂单撤销, 退还保证金
    /// @param optionId 目标期权 ID
    function cancelOption(uint256 optionId) external;

    /// @notice 行权 (仅到期时可行权, 欧式期权)
    /// @param optionId 期权合约 ID
    /// @return payout  行权收益
    function exercise(uint256 optionId) external returns (uint256 payout);

    /// @notice 到期结算 (任何人可调用, 处理过期期权)
    /// @param optionId 期权合约 ID
    function settle(uint256 optionId) external;

    // ============ 查询操作 ============

    /// @notice 获取期权详情
    function getOption(uint256 optionId) external view returns (Option memory);

    /// @notice 计算期权权利金 (不执行, 仅预览)
    function calculatePremium(
        OptionType optionType,
        address underlying,
        uint256 strikePrice,
        uint256 expiry,
        uint256 amount
    ) external view returns (uint256 premium);

    /// @notice 获取用户所有期权 ID
    function getUserOptions(address user) external view returns (uint256[] memory);

    /// @notice 获取期权池信息
    function getPool(address underlying, address quoteAsset) external view returns (OptionPool memory);
}
