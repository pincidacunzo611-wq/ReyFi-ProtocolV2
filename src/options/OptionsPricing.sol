// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title OptionsPricing - 期权定价模型
/// @notice Black-Scholes 简化定价模型 (链上可计算版本)
/// @dev 🔀 可替换合约 (无状态, 部署新版本后在 OptionsMarket 中切换)
///
/// 定价公式:
///   期权费 = 内在价值 + 时间价值
///   内在价值_Call = max(0, 现价 - 行权价)
///   内在价值_Put  = max(0, 行权价 - 现价)
///   时间价值 ≈ σ × √T × S × 调整系数
///
/// 其中:
///   σ = 隐含波动率 (由期权池供需决定)
///   T = 到期时间 (年化)
///   S = 标的现价
///   调整系数 = 基于 veREY 的折扣 (0.7 ~ 1.0)
///
/// veREY 保费折扣:
///   0       veREY → 0%   折扣 (系数 1.0)
///   1,000   veREY → 10%  折扣 (系数 0.9)
///   10,000  veREY → 20%  折扣 (系数 0.8)
///   100,000 veREY → 30%  折扣 (系数 0.7)
contract OptionsPricing {
    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    uint256 public constant PRICE_PRECISION = 1e8; // 与 PriceOracle 一致

    /// @notice 一年的秒数 (365.25 天)
    uint256 public constant SECONDS_PER_YEAR = 365.25 days;

    /// @notice 最小时间价值系数 (防止零时间价值)
    uint256 public constant MIN_TIME_VALUE_FACTOR = 1e15; // 0.001

    // ============ veREY 折扣阈值 ============

    uint256 public constant DISCOUNT_TIER_1 = 0;
    uint256 public constant DISCOUNT_TIER_2 = 1_000e18;
    uint256 public constant DISCOUNT_TIER_3 = 10_000e18;
    uint256 public constant DISCOUNT_TIER_4 = 100_000e18;

    uint256 public constant DISCOUNT_FACTOR_1 = 1e18;      // 100% (无折扣)
    uint256 public constant DISCOUNT_FACTOR_2 = 0.9e18;     // 90% (10% 折扣)
    uint256 public constant DISCOUNT_FACTOR_3 = 0.8e18;     // 80% (20% 折扣)
    uint256 public constant DISCOUNT_FACTOR_4 = 0.7e18;     // 70% (30% 折扣)

    // ============ 定价函数 ============

    /// @notice 计算期权权利金
    /// @param isCall          true = Call, false = Put
    /// @param spotPrice       标的资产当前价格 (8位精度)
    /// @param strikePrice     行权价 (8位精度)
    /// @param timeToExpiry    距到期时间 (秒)
    /// @param impliedVol      隐含波动率 (1e18 精度, 如 0.5e18 = 50%)
    /// @param amount          标的数量 (18位精度)
    /// @param veREYBalance    买方的 veREY 余额 (用于折扣)
    /// @return premium        权利金 (以计价资产计, 18位精度)
    function calculatePremium(
        bool isCall,
        uint256 spotPrice,
        uint256 strikePrice,
        uint256 timeToExpiry,
        uint256 impliedVol,
        uint256 amount,
        uint256 veREYBalance
    ) external pure returns (uint256 premium) {
        require(spotPrice > 0, "OptionsPricing: zero spot price");
        require(strikePrice > 0, "OptionsPricing: zero strike price");
        require(timeToExpiry > 0, "OptionsPricing: expired");
        require(amount > 0, "OptionsPricing: zero amount");

        // 1. 计算内在价值 (每单位标的)
        uint256 intrinsicValue = _calculateIntrinsicValue(isCall, spotPrice, strikePrice);

        // 2. 计算时间价值 (每单位标的)
        uint256 timeValue = _calculateTimeValue(spotPrice, timeToExpiry, impliedVol);

        // 3. 总权利金(每单位) = 内在价值 + 时间价值
        uint256 premiumPerUnit = intrinsicValue + timeValue;

        // 4. 总权利金 = 每单位权利金 × 数量
        premium = (premiumPerUnit * amount) / PRECISION;

        // 5. 应用 veREY 折扣
        uint256 discountFactor = _getDiscountFactor(veREYBalance);
        premium = (premium * discountFactor) / PRECISION;

        // 6. 确保最低权利金 (防止零成本买入)
        uint256 minPremium = (amount * spotPrice * 1e10) / (PRICE_PRECISION * 1000); // 0.1% of notional
        if (premium < minPremium) {
            premium = minPremium;
        }
    }

    /// @notice 计算期权的内在价值 (每单位标的)
    /// @param isCall     是否为看涨期权
    /// @param spotPrice  现价 (8位精度)
    /// @param strikePrice 行权价 (8位精度)
    /// @return intrinsic 内在价值 (18位精度)
    function calculateIntrinsicValue(
        bool isCall,
        uint256 spotPrice,
        uint256 strikePrice
    ) external pure returns (uint256) {
        return _calculateIntrinsicValue(isCall, spotPrice, strikePrice);
    }

    /// @notice 计算时间价值 (每单位标的)
    /// @param spotPrice     现价 (8位精度)
    /// @param timeToExpiry  距到期秒数
    /// @param impliedVol    隐含波动率 (1e18 精度)
    /// @return timeValue    时间价值 (18位精度)
    function calculateTimeValue(
        uint256 spotPrice,
        uint256 timeToExpiry,
        uint256 impliedVol
    ) external pure returns (uint256) {
        return _calculateTimeValue(spotPrice, timeToExpiry, impliedVol);
    }

    /// @notice 获取 veREY 折扣系数
    /// @param veREYBalance  用户 veREY 余额
    /// @return factor       折扣系数 (1e18 精度, 如 0.7e18 = 30%折扣)
    function getDiscountFactor(uint256 veREYBalance) external pure returns (uint256) {
        return _getDiscountFactor(veREYBalance);
    }

    /// @notice 计算期权卖方所需最低保证金
    /// @param isCall      是否为看涨期权
    /// @param spotPrice   现价 (8位精度)
    /// @param strikePrice 行权价 (8位精度)
    /// @param amount      标的数量 (18位精度)
    /// @return required   最低保证金 (18位精度)
    function calculateMinCollateral(
        bool isCall,
        uint256 spotPrice,
        uint256 strikePrice,
        uint256 amount
    ) external pure returns (uint256 required) {
        if (isCall) {
            // Call 卖方: 锁定标的资产
            // 最低保证金 = max(标的数量, 标的数量 × 现价/行权价 × 1.2)
            // 简化: 锁定 120% 的标的数量对应价值
            required = (amount * 120) / 100;
        } else {
            // Put 卖方: 锁定行权价等值的计价资产
            // 最低保证金 = 标的数量 × 行权价 × 1.2
            // 转换: amount(18精度) × strikePrice(8精度) → 18精度
            required = (amount * strikePrice * 120) / (PRICE_PRECISION * 100);
        }
    }

    // ============ 内部函数 ============

    /// @dev 计算内在价值
    function _calculateIntrinsicValue(
        bool isCall,
        uint256 spotPrice,
        uint256 strikePrice
    ) internal pure returns (uint256) {
        if (isCall) {
            // Call: max(0, spot - strike) 转换为 18位精度
            if (spotPrice > strikePrice) {
                return ((spotPrice - strikePrice) * PRECISION) / PRICE_PRECISION;
            }
            return 0;
        } else {
            // Put: max(0, strike - spot) 转换为 18位精度
            if (strikePrice > spotPrice) {
                return ((strikePrice - spotPrice) * PRECISION) / PRICE_PRECISION;
            }
            return 0;
        }
    }

    /// @dev 计算时间价值 (Black-Scholes 简化)
    ///   时间价值 ≈ σ × √T × S
    ///   σ = 隐含波动率
    ///   T = 到期时间 (年化)
    ///   S = 标的现价
    function _calculateTimeValue(
        uint256 spotPrice,
        uint256 timeToExpiry,
        uint256 impliedVol
    ) internal pure returns (uint256) {
        // T = timeToExpiry / SECONDS_PER_YEAR (年化, 1e18精度)
        uint256 tAnnualized = (timeToExpiry * PRECISION) / SECONDS_PER_YEAR;

        // √T (使用牛顿法近似)
        uint256 sqrtT = _sqrt(tAnnualized);

        // 时间价值 = σ × √T × S
        // σ(1e18) × sqrtT(1e9, 因为 sqrt(1e18)=1e9) × spotPrice(1e8)
        // 最终: 1e18 × 1e9 × 1e8 / (1e9 × 1e8) = 1e18
        uint256 timeValue = (impliedVol * sqrtT * spotPrice) / (1e9 * PRICE_PRECISION);

        // 确保最小时间价值
        if (timeValue < MIN_TIME_VALUE_FACTOR) {
            timeValue = MIN_TIME_VALUE_FACTOR;
        }

        return timeValue;
    }

    /// @dev veREY 折扣系数
    function _getDiscountFactor(uint256 veREYBalance) internal pure returns (uint256) {
        if (veREYBalance >= DISCOUNT_TIER_4) {
            return DISCOUNT_FACTOR_4; // 30% 折扣
        } else if (veREYBalance >= DISCOUNT_TIER_3) {
            return DISCOUNT_FACTOR_3; // 20% 折扣
        } else if (veREYBalance >= DISCOUNT_TIER_2) {
            return DISCOUNT_FACTOR_2; // 10% 折扣
        } else {
            return DISCOUNT_FACTOR_1; // 无折扣
        }
    }

    /// @dev 整数平方根 (牛顿法)
    ///      输入: x (1e18 精度), 输出: √x (1e9 精度)
    function _sqrt(uint256 x) internal pure returns (uint256) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        uint256 y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
        // y 现在是 √(x), 但 x 的精度是 1e18,
        // 所以 √(1e18) = 1e9, 输出精度是 1e9
        return y;
    }
}
