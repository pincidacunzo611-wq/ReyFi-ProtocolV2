// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title FundingRate - 资金费率计算
/// @notice 永续合约资金费率计算模型
/// @dev 🔀 可替换合约 (无状态, 部署新版本后在 PerpetualMarket 中切换)
///
/// 资金费率公式:
///   fundingRate = clamp(
///     (markPrice - indexPrice) / indexPrice,
///     -0.1%,
///     +0.1%
///   ) × 时间系数
///
/// 结算周期:
///   每 8 小时结算一次
///   标记价格 > 现货价格: 多头支付空头 (抑制过度看多)
///   标记价格 < 现货价格: 空头支付多头 (抑制过度看空)
///
/// 标记价格计算:
///   markPrice = indexPrice × (1 + 资金费率时间加权)
///   实际使用中, markPrice 可由订单簿加权或 TWAP 确定
///   简化: markPrice ≈ indexPrice + 多空不平衡导致的偏差
contract FundingRate {
    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    uint256 public constant PRICE_PRECISION = 1e8;

    /// @notice 资金费率上限 (+0.1%)
    int256 public constant MAX_FUNDING_RATE = 0.001e18; // 0.1%
    /// @notice 资金费率下限 (-0.1%)
    int256 public constant MIN_FUNDING_RATE = -0.001e18; // -0.1%

    /// @notice 资金费率结算间隔 (8小时)
    uint256 public constant FUNDING_INTERVAL = 8 hours;

    /// @notice 多空不平衡影响系数 (越大, 资金费率对不平衡越敏感)
    uint256 public constant IMBALANCE_FACTOR = 1e16; // 0.01

    // ============ 核心计算 ============

    /// @notice 计算当前资金费率
    /// @param markPrice      标记价格 (8位精度)
    /// @param indexPrice     现货指数价格 (8位精度)
    /// @return fundingRate   资金费率 (1e18 精度, 正 = 多头付空头)
    function calculateFundingRate(
        uint256 markPrice,
        uint256 indexPrice
    ) external pure returns (int256 fundingRate) {
        require(indexPrice > 0, "FundingRate: zero index price");

        // fundingRate = (markPrice - indexPrice) / indexPrice
        int256 priceDiff = int256(markPrice) - int256(indexPrice);
        fundingRate = (priceDiff * int256(PRECISION)) / int256(indexPrice);

        // clamp to [-0.1%, +0.1%]
        fundingRate = _clamp(fundingRate, MIN_FUNDING_RATE, MAX_FUNDING_RATE);
    }

    /// @notice 计算基于多空持仓不平衡的标记价格
    /// @dev markPrice = indexPrice × (1 + imbalance × IMBALANCE_FACTOR)
    ///      imbalance = (longOI - shortOI) / (longOI + shortOI)
    /// @param indexPrice      现货指数价格 (8位精度)
    /// @param longOpenInterest  多头未平仓量
    /// @param shortOpenInterest 空头未平仓量
    /// @return markPrice      标记价格 (8位精度)
    function calculateMarkPrice(
        uint256 indexPrice,
        uint256 longOpenInterest,
        uint256 shortOpenInterest
    ) external pure returns (uint256 markPrice) {
        require(indexPrice > 0, "FundingRate: zero index price");

        uint256 totalOI = longOpenInterest + shortOpenInterest;
        if (totalOI == 0) {
            return indexPrice; // 无持仓时, 标记价格 = 指数价格
        }

        // imbalance = (longOI - shortOI) / totalOI, 以 int256 计算
        int256 imbalance = ((int256(longOpenInterest) -
            int256(shortOpenInterest)) * int256(PRECISION)) / int256(totalOI);

        // markPrice = indexPrice × (1 + imbalance × IMBALANCE_FACTOR / PRECISION)
        int256 adjustment = (imbalance * int256(IMBALANCE_FACTOR)) /
            int256(PRECISION);

        // 限制调整幅度不超过 ±5%
        int256 maxAdj = (int256(indexPrice) * 5) / 100;
        adjustment = _clamp(adjustment, -maxAdj, maxAdj);

        int256 result = int256(indexPrice) +
            (int256(indexPrice) * adjustment) /
            int256(PRECISION);
        require(result > 0, "FundingRate: negative mark price");
        markPrice = uint256(result);
    }

    /// @notice 计算单个头寸的资金费用
    /// @dev funding = size × (accFundingPerSize_now - accFundingPerSize_open)
    ///      多头 fundingRate > 0 → 支付; 空头 fundingRate > 0 → 收取
    /// @param size              头寸规模 (18位精度)
    /// @param isLong            是否做多
    /// @param accFundingNow     当前累计资金费率
    /// @param accFundingAtOpen  开仓时累计资金费率
    /// @return funding          应付/应收资金 (正 = 需支付, 负 = 应收)
    function calculatePositionFunding(
        uint256 size,
        bool isLong,
        int256 accFundingNow,
        int256 accFundingAtOpen
    ) external pure returns (int256 funding) {
        int256 fundingDelta = accFundingNow - accFundingAtOpen;
        funding = (int256(size) * fundingDelta) / int256(PRECISION);

        // 多头: 正资金费率 → 支付; 负资金费率 → 收取
        // 空头: 正资金费率 → 收取; 负资金费率 → 支付
        if (!isLong) {
            funding = -funding;
        }
    }

    /// @notice 检查是否到达下一个资金费率结算时间
    /// @param lastFundingTime 上次结算时间
    /// @return shouldSettle   是否应结算
    /// @return periods        经过的结算周期数
    function shouldSettleFunding(
        uint256 lastFundingTime
    ) external view returns (bool shouldSettle, uint256 periods) {
        if (block.timestamp <= lastFundingTime) return (false, 0);
        uint256 elapsed = block.timestamp - lastFundingTime;
        periods = elapsed / FUNDING_INTERVAL;
        shouldSettle = periods > 0;
    }

    /// @notice 计算年化资金费率 (用于展示)
    /// @param currentRate 当前 8 小时资金费率 (1e18 精度)
    /// @return annualRate 年化资金费率
    function annualizedRate(
        int256 currentRate
    ) external pure returns (int256 annualRate) {
        // 每天 3 次结算 × 365 天
        annualRate = currentRate * 3 * 365;
    }

    // ============ 内部函数 ============

    /// @dev clamp 函数: 将值限制在 [min, max] 范围内
    function _clamp(
        int256 value,
        int256 minVal,
        int256 maxVal
    ) internal pure returns (int256) {
        if (value < minVal) return minVal;
        if (value > maxVal) return maxVal;
        return value;
    }
}
