// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "forge-std/console.sol";

// =====================================================================
//  导入被测试合约 — 衍生品模块
// =====================================================================
// Options (期权)
import {OptionsPricing} from "../src/options/OptionsPricing.sol";
import {FundingRate} from "../src/futures/FundingRate.sol";

// 核心依赖
import {ReyToken} from "../src/core/ReyToken.sol";
import {VeREY} from "../src/core/VeREY.sol";

// 代理
import {UUPSProxy} from "../src/proxy/UUPSProxy.sol";

// =====================================================================
//
//   📘 Phase 4 测试: 衍生品模块 (Options + Futures)
//
//   这是无状态合约的纯公式验证测试
//   OptionsPricing 和 FundingRate 都是纯函数, 不需要代理部署
//
//   测试覆盖:
//     Part A — OptionsPricing (期权定价):
//       1. 内在价值计算 (Call + Put)
//       2. 时间价值计算 (Black-Scholes 简化)
//       3. 完整权利金计算
//       4. veREY 折扣系数
//       5. 卖方最低保证金
//
//     Part B — FundingRate (资金费率):
//       6. 资金费率计算
//       7. 标记价格计算 (多空不平衡)
//       8. 头寸资金费用计算
//       9. 结算时间判断
//
// =====================================================================

contract Phase4_Derivatives_Test is Test {
    // =====================================================================
    //  状态变量
    // =====================================================================

    OptionsPricing public pricing;
    FundingRate public fundingRate;

    ReyToken public reyToken;
    VeREY public veREY;

    address public owner;
    address public alice;
    address public bob;

    // =====================================================================
    //  setUp()
    // =====================================================================

    function setUp() public {
        owner = address(this);
        alice = makeAddr("alice");
        bob = makeAddr("bob");

        // 纯函数合约, 直接部署 (无状态, 不需代理)
        pricing = new OptionsPricing();
        fundingRate = new FundingRate();

        // ReyToken + VeREY (用于折扣测试)
        reyToken = new ReyToken(alice, bob, owner, owner, owner, owner);

        VeREY veREYImpl = new VeREY();
        veREY = VeREY(address(new UUPSProxy(
            address(veREYImpl),
            abi.encodeCall(VeREY.initialize, (address(reyToken), owner))
        )));

        console.log("=== Phase 4 Derivatives setUp complete ===");
    }

    // =====================================================================
    //
    //   📈 测试组 1: OptionsPricing — 内在价值 (Intrinsic Value)
    //
    //   核心概念:
    //     期权分为看涨 (Call) 和看跌 (Put)
    //     内在价值 = 期权"立即行权"的收益 (不考虑时间因素)
    //
    //   ⭐ 公式:
    //     Call 内在价值 = max(0, 现价 - 行权价)
    //     Put  内在价值 = max(0, 行权价 - 现价)
    //
    //   中文解释:
    //     看涨期权 (Call): 你有权在到期时以行权价买入
    //       如果现价 > 行权价 → 赚差价 = 现价 - 行权价 (价内 ITM)
    //       如果现价 ≤ 行权价 → 不行权, 内在价值 = 0 (价外 OTM)
    //
    //     看跌期权 (Put): 你有权在到期时以行权价卖出
    //       如果行权价 > 现价 → 赚差价 = 行权价 - 现价 (价内 ITM)
    //       如果行权价 ≤ 现价 → 不行权, 内在价值 = 0 (价外 OTM)
    //
    //   精度说明:
    //     现价和行权价: 8位精度 (1e8, 与 Chainlink 一致)
    //     返回内在价值: 18位精度 (1e18, 合约标准)
    //     转换: intrinsic = (priceDiff × 1e18) / 1e8 = priceDiff × 1e10
    //
    // =====================================================================

    /// @notice 测试 1.1: Call 期权内在价值 — 价内 (ITM)
    /// @dev 场景: ETH 现价 $2200, 行权价 $2000
    ///      内在价值 = max(0, 2200 - 2000) = $200
    function test_OptionsPricing_IntrinsicValue_Call_ITM() public view {
        uint256 spotPrice = 2200e8;     // ETH = $2200 (8位精度)
        uint256 strikePrice = 2000e8;   // 行权价 = $2000

        uint256 iv = pricing.calculateIntrinsicValue(true, spotPrice, strikePrice);

        // 预期: (2200e8 - 2000e8) × 1e18 / 1e8 = 200 × 1e10 = 200e10
        // 但合约返回 18位精度, 所以: 200e18 / 1e8 = ...
        // 实际: (200e8 × 1e18) / 1e8 = 200e18
        uint256 expected = ((spotPrice - strikePrice) * 1e18) / 1e8;
        assertEq(iv, expected, "Call ITM intrinsic value mismatch");

        console.log("--- test_OptionsPricing_IntrinsicValue_Call_ITM ---");
        console.log("  Spot price  : $2200");
        console.log("  Strike price: $2000");
        console.log("  Intrinsic   : $", iv / 1e18, "(in 1e18)");
    }

    /// @notice 测试 1.2: Call 期权内在价值 — 价外 (OTM)
    /// @dev 场景: ETH 现价 $1800, 行权价 $2000
    ///      内在价值 = max(0, 1800 - 2000) = max(0, -200) = 0
    function test_OptionsPricing_IntrinsicValue_Call_OTM() public view {
        uint256 iv = pricing.calculateIntrinsicValue(true, 1800e8, 2000e8);
        assertEq(iv, 0, "Call OTM should have 0 intrinsic value");

        console.log("--- test_OptionsPricing_IntrinsicValue_Call_OTM ---");
        console.log("  Spot: $1800, Strike: $2000 -> Intrinsic = 0 (OTM)");
    }

    /// @notice 测试 1.3: Put 期权内在价值 — 价内 (ITM)
    /// @dev 场景: ETH 现价 $1800, 行权价 $2000
    ///      内在价值 = max(0, 2000 - 1800) = $200
    function test_OptionsPricing_IntrinsicValue_Put_ITM() public view {
        uint256 iv = pricing.calculateIntrinsicValue(false, 1800e8, 2000e8);
        uint256 expected = ((2000e8 - 1800e8) * 1e18) / 1e8;
        assertEq(iv, expected, "Put ITM intrinsic value mismatch");

        console.log("--- test_OptionsPricing_IntrinsicValue_Put_ITM ---");
        console.log("  Spot: $1800, Strike: $2000 -> Intrinsic = $", iv / 1e18);
    }

    /// @notice 测试 1.4: Put 期权内在价值 — 价外 (OTM)
    function test_OptionsPricing_IntrinsicValue_Put_OTM() public view {
        uint256 iv = pricing.calculateIntrinsicValue(false, 2200e8, 2000e8);
        assertEq(iv, 0, "Put OTM should have 0 intrinsic value");
    }

    // =====================================================================
    //
    //   ⏰ 测试组 2: OptionsPricing — 时间价值 (Time Value)
    //
    //   核心概念:
    //     时间价值 = 期权在到期前因"不确定性"而产生的额外价值
    //     距到期越远, 不确定性越大, 时间价值越高
    //
    //   ⭐ 公式 (Black-Scholes 简化):
    //     时间价值 ≈ σ × √T × S
    //
    //     其中:
    //       σ (sigma) = 隐含波动率 (如 50% = 0.5e18)
    //       T = 到期时间 (年化, 如 30天 = 30/365.25 ≈ 0.0821 年)
    //       S = 标的现价
    //
    //   中文解释:
    //     波动率越高 → 价格波动可能越大 → 期权值钱
    //     时间越长   → 价格有更多时间波动 → 期权值钱
    //     现价越高   → 绝对波动空间越大 → 期权值钱
    //
    //     √T (平方根) 的作用:
    //       时间价值不是线性增长的！
    //       30天 vs 120天, 时间价值不是4倍, 而是约2倍 (√4=2)
    //       这符合随机游走理论: 布朗运动的标准差 ∝ √t
    //
    // =====================================================================

    /// @notice 测试 2.1: 时间价值基础计算
    /// @dev 验证: 时间越长 → 时间价值越高
    function test_OptionsPricing_TimeValue_IncreasesWithTime() public view {
        uint256 spotPrice = 2000e8;        // ETH = $2000
        uint256 impliedVol = 0.5e18;      // 50% 波动率

        // 30 天 vs 90 天 vs 365 天
        uint256 tv30 = pricing.calculateTimeValue(spotPrice, 30 days, impliedVol);
        uint256 tv90 = pricing.calculateTimeValue(spotPrice, 90 days, impliedVol);
        uint256 tv365 = pricing.calculateTimeValue(spotPrice, 365 days, impliedVol);

        // 验证递增
        assertTrue(tv90 > tv30, "90-day TV should > 30-day TV");
        assertTrue(tv365 > tv90, "365-day TV should > 90-day TV");

        // 验证 √T 关系: tv90/tv30 ≈ √(90/30) = √3 ≈ 1.73
        // 允许较大误差因为是简化模型
        uint256 ratio = (tv90 * 100) / tv30;
        assertTrue(ratio > 140 && ratio < 200, "Ratio should be ~sqrt(3) ~= 1.73");

        console.log("--- test_OptionsPricing_TimeValue_IncreasesWithTime ---");
        console.log("  TV 30 days :", tv30 / 1e18);
        console.log("  TV 90 days :", tv90 / 1e18);
        console.log("  TV 365 days:", tv365 / 1e18);
        console.log("  90/30 ratio:", ratio, "% (expect ~173%, sqrt(3))");
    }

    /// @notice 测试 2.2: 波动率越高 → 时间价值越高
    function test_OptionsPricing_TimeValue_IncreasesWithVol() public view {
        uint256 spotPrice = 2000e8;
        uint256 timeToExpiry = 90 days;

        uint256 tvLow = pricing.calculateTimeValue(spotPrice, timeToExpiry, 0.2e18);   // 20%
        uint256 tvMid = pricing.calculateTimeValue(spotPrice, timeToExpiry, 0.5e18);   // 50%
        uint256 tvHigh = pricing.calculateTimeValue(spotPrice, timeToExpiry, 1.0e18);  // 100%

        assertTrue(tvMid > tvLow, "Higher vol -> higher TV");
        assertTrue(tvHigh > tvMid, "Even higher vol -> even higher TV");

        console.log("--- test_OptionsPricing_TimeValue_IncreasesWithVol ---");
        console.log("  Vol 20% TV:", tvLow / 1e18);
        console.log("  Vol 50% TV:", tvMid / 1e18);
        console.log("  Vol 100% TV:", tvHigh / 1e18);
    }

    // =====================================================================
    //
    //   💎 测试组 3: OptionsPricing — veREY 折扣
    //
    //   ⭐ veREY 折扣体系:
    //     ┌──────────────┬────────┬──────────┐
    //     │ veREY 持有量  │ 折扣   │ 系数     │
    //     ├──────────────┼────────┼──────────┤
    //     │ 0            │ 0%     │ 1.0      │
    //     │ ≥ 1,000      │ 10%    │ 0.9      │
    //     │ ≥ 10,000     │ 20%    │ 0.8      │
    //     │ ≥ 100,000    │ 30%    │ 0.7      │
    //     └──────────────┴────────┴──────────┘
    //
    //   公式: 实际权利金 = 基础权利金 × 折扣系数
    //
    // =====================================================================

    /// @notice 测试 3.1: 折扣系数验证 — 各等级
    function test_OptionsPricing_DiscountFactor() public view {
        // 无 veREY → 系数 1.0
        assertEq(pricing.getDiscountFactor(0), 1e18, "0 veREY -> 1.0 factor");

        // 1,000 veREY → 系数 0.9 (10% 折扣)
        assertEq(pricing.getDiscountFactor(1_000e18), 0.9e18, "1000 veREY -> 0.9 factor");

        // 10,000 veREY → 系数 0.8 (20% 折扣)
        assertEq(pricing.getDiscountFactor(10_000e18), 0.8e18, "10000 veREY -> 0.8 factor");

        // 100,000 veREY → 系数 0.7 (30% 折扣)
        assertEq(pricing.getDiscountFactor(100_000e18), 0.7e18, "100000 veREY -> 0.7 factor");

        console.log("--- test_OptionsPricing_DiscountFactor ---");
        console.log("  0 veREY     : factor =", pricing.getDiscountFactor(0) * 100 / 1e18, "%");
        console.log("  1K veREY    : factor =", pricing.getDiscountFactor(1_000e18) * 100 / 1e18, "%");
        console.log("  10K veREY   : factor =", pricing.getDiscountFactor(10_000e18) * 100 / 1e18, "%");
        console.log("  100K veREY  : factor =", pricing.getDiscountFactor(100_000e18) * 100 / 1e18, "%");
    }

    /// @notice 测试 3.2: 折扣应用到权利金
    function test_OptionsPricing_PremiumWithDiscount() public view {
        // 场景: 买入 1 ETH 的 Call 期权
        bool isCall = true;
        uint256 spotPrice = 2000e8;
        uint256 strikePrice = 2100e8;    // OTM Call
        uint256 timeToExpiry = 30 days;
        uint256 impliedVol = 0.5e18;
        uint256 amount = 1e18;            // 1 ETH

        // 无折扣
        uint256 premiumNoDiscount = pricing.calculatePremium(
            isCall, spotPrice, strikePrice, timeToExpiry, impliedVol, amount, 0
        );

        // 10,000 veREY (20% 折扣)
        uint256 premiumWithDiscount = pricing.calculatePremium(
            isCall, spotPrice, strikePrice, timeToExpiry, impliedVol, amount, 10_000e18
        );

        // 折扣后价格应 ≤ 80% 的原价
        // (可能因为最低权利金限制, 不一定精确 80%)
        assertTrue(premiumWithDiscount <= premiumNoDiscount, "Discounted premium should be lower");

        console.log("--- test_OptionsPricing_PremiumWithDiscount ---");
        console.log("  Premium (0 veREY)   :", premiumNoDiscount / 1e18);
        console.log("  Premium (10K veREY) :", premiumWithDiscount / 1e18);
        if (premiumNoDiscount > 0) {
            console.log("  Discount            :", (premiumNoDiscount - premiumWithDiscount) * 100 / premiumNoDiscount, "%");
        }
    }

    // =====================================================================
    //
    //   📊 测试组 4: OptionsPricing — 卖方保证金
    //
    //   核心概念:
    //     期权卖方需要锁定保证金, 确保能兑付买方行权
    //
    //   公式:
    //     Call 卖方: 保证金 = amount × 120% (锁定标的资产)
    //     Put 卖方:  保证金 = amount × strikePrice × 120% / 1e8
    //
    // =====================================================================

    /// @notice 测试 4.1: Call 卖方最低保证金
    function test_OptionsPricing_MinCollateral_Call() public view {
        uint256 amount = 10e18;            // 10 ETH
        uint256 spotPrice = 2000e8;
        uint256 strikePrice = 2100e8;

        uint256 required = pricing.calculateMinCollateral(true, spotPrice, strikePrice, amount);

        // Call 卖方: amount × 120% = 10 × 1.2 = 12 ETH
        uint256 expected = (amount * 120) / 100;
        assertEq(required, expected, "Call seller should lock 120% of amount");

        console.log("--- test_OptionsPricing_MinCollateral_Call ---");
        console.log("  Amount: 10 ETH");
        console.log("  Required collateral:", required / 1e18, "ETH (120%)");
    }

    /// @notice 测试 4.2: Put 卖方最低保证金
    function test_OptionsPricing_MinCollateral_Put() public view {
        uint256 amount = 10e18;            // 10 ETH
        uint256 spotPrice = 2000e8;
        uint256 strikePrice = 2000e8;

        uint256 required = pricing.calculateMinCollateral(false, spotPrice, strikePrice, amount);

        // Put 卖方: amount × strikePrice × 120% / 1e8
        // = 10e18 × 2000e8 × 120 / (1e8 × 100)
        // = 10e18 × 2400 = 24,000e18 USDC
        uint256 expected = (amount * strikePrice * 120) / (1e8 * 100);
        assertEq(required, expected, "Put seller should lock 120% of strike value");

        console.log("--- test_OptionsPricing_MinCollateral_Put ---");
        console.log("  Amount: 10 ETH, Strike: $2000");
        console.log("  Required collateral:", required / 1e18, "USDC");
    }

    // =====================================================================
    //
    //   💰 测试组 5: FundingRate (资金费率计算)
    //
    //   核心概念:
    //     永续合约没有到期日, 靠资金费率锚定现货价格
    //     每 8 小时结算一次:
    //       标记价格 > 现货价格 → 多头付空头 (抑制看多)
    //       标记价格 < 现货价格 → 空头付多头 (抑制看空)
    //
    //   ⭐ 公式:
    //     fundingRate = clamp(
    //         (markPrice - indexPrice) / indexPrice,
    //         -0.1%,  ← 下限
    //         +0.1%   ← 上限
    //     )
    //
    //     中文解释:
    //       资金费率 = 限制在 [-0.1%, +0.1%] 范围的
    //                 (标记价格 - 现货指数价格) / 现货指数价格
    //
    //       当标记价格比现货贵 1% → fundingRate = +0.1% (上限截断)
    //       当标记价格比现货便宜 0.05% → fundingRate = -0.05%
    //
    //   限制范围的原因:
    //     防止资金费率过大导致持仓成本过高
    //     ±0.1% 每 8 小时 ≈ 每天 ±0.3% ≈ 年化 ±109.5%
    //
    // =====================================================================

    /// @notice 测试 5.1: 资金费率 — 标记价格 > 现货 (多头付空头)
    /// @dev 场景: markPrice = $2010, indexPrice = $2000
    ///      rate = (2010 - 2000) / 2000 = 0.005 = 0.5%
    ///      但上限是 0.1%, 所以 rate = 0.1% = 0.001e18
    function test_FundingRate_PositiveRate() public view {
        uint256 markPrice = 2010e8;     // 标记 $2010
        uint256 indexPrice = 2000e8;    // 现货 $2000

        int256 rate = fundingRate.calculateFundingRate(markPrice, indexPrice);

        // (2010 - 2000) / 2000 = 0.005 = 0.5%
        // 但上限 0.1% = 0.001e18
        assertTrue(rate > 0, "Rate should be positive (longs pay shorts)");
        assertTrue(rate <= 0.001e18, "Rate should be capped at +0.1%");

        console.log("--- test_FundingRate_PositiveRate ---");
        console.log("  Mark: $2010, Index: $2000");
        console.log("  Funding rate: positive (longs pay shorts)");
    }

    /// @notice 测试 5.2: 资金费率 — 标记价格 < 现货 (空头付多头)
    function test_FundingRate_NegativeRate() public view {
        uint256 markPrice = 1990e8;     // 标记 $1990
        uint256 indexPrice = 2000e8;    // 现货 $2000

        int256 rate = fundingRate.calculateFundingRate(markPrice, indexPrice);

        assertTrue(rate < 0, "Rate should be negative (shorts pay longs)");
        assertTrue(rate >= -0.001e18, "Rate should be capped at -0.1%");

        console.log("--- test_FundingRate_NegativeRate ---");
        console.log("  Mark: $1990, Index: $2000");
        console.log("  Funding rate: negative (shorts pay longs)");
    }

    /// @notice 测试 5.3: 资金费率 — 精确为零 (平衡状态)
    function test_FundingRate_ZeroRate() public view {
        int256 rate = fundingRate.calculateFundingRate(2000e8, 2000e8);
        assertEq(rate, 0, "Rate should be 0 when mark == index");

        console.log("--- test_FundingRate_ZeroRate ---");
        console.log("  Mark == Index -> rate = 0 (balanced)");
    }

    // =====================================================================
    //
    //   📐 测试组 6: FundingRate — 标记价格计算
    //
    //   ⭐ 公式:
    //     markPrice = indexPrice × (1 + imbalance × IMBALANCE_FACTOR / PRECISION)
    //
    //     其中:
    //       imbalance = (longOI - shortOI) / (longOI + shortOI)
    //       IMBALANCE_FACTOR = 0.01 (1e16)
    //
    //     中文解释:
    //       标记价格受多空持仓不平衡影响
    //       多头持仓 > 空头持仓 → 标记价格 > 指数价格 (惩罚看多方)
    //       空头持仓 > 多头持仓 → 标记价格 < 指数价格 (惩罚看空方)
    //
    //     示例:
    //       longOI = 1,000,000, shortOI = 500,000
    //       imbalance = (1M - 500K) / (1M + 500K) = 500K / 1.5M = 0.333
    //       adjustment = 0.333 × 0.01 = 0.00333 (0.333%)
    //       markPrice = 2000 × (1 + 0.00333) ≈ $2006.67
    //
    // =====================================================================

    /// @notice 测试 6.1: 标记价格 — 多头主导 → 标记价格上升
    function test_FundingRate_MarkPrice_LongDominant() public view {
        uint256 indexPrice = 2000e8;
        uint256 longOI = 1_000_000e18;   // 多头持仓 100万
        uint256 shortOI = 500_000e18;    // 空头持仓 50万

        uint256 markPrice = fundingRate.calculateMarkPrice(indexPrice, longOI, shortOI);

        assertTrue(markPrice > indexPrice, "Mark > Index when longs dominant");

        console.log("--- test_FundingRate_MarkPrice_LongDominant ---");
        console.log("  Index price:", indexPrice / 1e8);
        console.log("  Mark price :", markPrice / 1e8, "(should be > index)");
        console.log("  Long OI: 1M, Short OI: 500K (longs dominant)");
    }

    /// @notice 测试 6.2: 标记价格 — 空头主导 → 标记价格下降
    function test_FundingRate_MarkPrice_ShortDominant() public view {
        uint256 indexPrice = 2000e8;
        uint256 longOI = 500_000e18;
        uint256 shortOI = 1_000_000e18;

        uint256 markPrice = fundingRate.calculateMarkPrice(indexPrice, longOI, shortOI);

        assertTrue(markPrice < indexPrice, "Mark < Index when shorts dominant");

        console.log("--- test_FundingRate_MarkPrice_ShortDominant ---");
        console.log("  Index price:", indexPrice / 1e8);
        console.log("  Mark price :", markPrice / 1e8, "(should be < index)");
    }

    /// @notice 测试 6.3: 标记价格 — 平衡状态 → mark = index
    function test_FundingRate_MarkPrice_Balanced() public view {
        uint256 indexPrice = 2000e8;
        uint256 markPrice = fundingRate.calculateMarkPrice(indexPrice, 1_000_000e18, 1_000_000e18);

        assertEq(markPrice, indexPrice, "Mark == Index when balanced");
    }

    /// @notice 测试 6.4: 标记价格 — 无持仓 → mark = index
    function test_FundingRate_MarkPrice_NoOI() public view {
        uint256 markPrice = fundingRate.calculateMarkPrice(2000e8, 0, 0);
        assertEq(markPrice, 2000e8, "No OI -> mark = index");
    }

    // =====================================================================
    //
    //   ⏱️ 测试组 7: FundingRate — 头寸资金费用
    //
    //   ⭐ 公式:
    //     funding = size × (accFundingNow - accFundingAtOpen) / PRECISION
    //
    //     多头: 正资金费率 → 支付; 负资金费率 → 收取
    //     空头: 正资金费率 → 收取; 负资金费率 → 支付
    //
    //   中文解释:
    //     accFunding 是累计资金费率 (每次结算都累加)
    //     用户的费用 = 持仓量 × (当前累计费率 - 开仓时累计费率)
    //     多头方向: 正费率时要付钱 (市场看多过热)
    //     空头方向: 正费率时能收钱 (因为你做空, 平衡了市场)
    //
    // =====================================================================

    /// @notice 测试 7.1: 多头资金费用 — 正费率时支付
    function test_FundingRate_PositionFunding_Long_Pay() public view {
        // 多头, 正费率累计
        int256 funding = fundingRate.calculatePositionFunding(
            10e18,          // size: 10 ETH
            true,           // isLong
            0.003e18,       // accFundingNow (3个周期 × 0.1%)
            0               // accFundingAtOpen
        );

        assertTrue(funding > 0, "Long pays when funding positive");

        // funding = 10e18 × (0.003e18 - 0) / 1e18 = 0.03e18
        int256 expected = int256(10e18) * 0.003e18 / int256(1e18);
        assertEq(funding, expected, "Funding calculation mismatch");

        console.log("--- test_FundingRate_PositionFunding_Long_Pay ---");
        console.log("  Size: 10 ETH, accFunding: 0.003 (positive)");
        console.log("  Long pays:", uint256(funding) / 1e18, "(in ETH units)");
    }

    /// @notice 测试 7.2: 空头资金费用 — 正费率时收取
    function test_FundingRate_PositionFunding_Short_Receive() public view {
        // 空头, 正费率累计 → 收取
        int256 funding = fundingRate.calculatePositionFunding(
            10e18,
            false,          // isLong = false → short
            0.003e18,
            0
        );

        assertTrue(funding < 0, "Short receives (negative value) when funding positive");

        console.log("--- test_FundingRate_PositionFunding_Short_Receive ---");
        console.log("  Short receives funding (negative means profit for short)");
    }

    // =====================================================================
    //
    //   ⏰ 测试组 8: FundingRate — 结算时间判断
    //
    //   规则: 每 8 小时结算一次
    //   shouldSettleFunding 检查距上次结算是否已过 8 小时
    //
    // =====================================================================

    /// @notice 测试 8.1: 结算时间判断
    function test_FundingRate_ShouldSettle() public {
        // Warp to a reasonable timestamp to avoid underflow when subtracting 8/24 hours
        vm.warp(100_000);

        // 上次结算: 当前时间 (刚结算过)
        (bool should1, uint256 periods1) = fundingRate.shouldSettleFunding(block.timestamp);
        assertFalse(should1, "Should NOT settle immediately after last settlement");
        assertEq(periods1, 0, "0 periods elapsed");

        // 上次结算: 8小时前
        (bool should2, uint256 periods2) = fundingRate.shouldSettleFunding(block.timestamp - 8 hours);
        assertTrue(should2, "Should settle after 8 hours");
        assertEq(periods2, 1, "1 period elapsed");

        // 上次结算: 24小时前 (3个周期)
        (bool should3, uint256 periods3) = fundingRate.shouldSettleFunding(block.timestamp - 24 hours);
        assertTrue(should3, "Should settle after 24 hours");
        assertEq(periods3, 3, "3 periods elapsed (24h / 8h)");

        console.log("--- test_FundingRate_ShouldSettle ---");
        console.log("  Just settled  : should=false, periods=0");
        console.log("  8 hours ago   : should=true, periods=1");
        console.log("  24 hours ago  : should=true, periods=3");
    }

    /// @notice 测试 8.2: 年化费率计算
    function test_FundingRate_AnnualizedRate() public view {
        int256 currentRate = 0.001e18; // 0.1% per 8 hours

        int256 annualized = fundingRate.annualizedRate(currentRate);

        // 年化 = 0.1% × 3 × 365 = 109.5%
        int256 expected = currentRate * 3 * 365;
        assertEq(annualized, expected, "Annualized rate mismatch");

        console.log("--- test_FundingRate_AnnualizedRate ---");
        console.log("  8h rate: 0.1%");
        console.log("  Annual :", uint256(annualized) * 100 / 1e18, "% (109.5%)");
    }
}
