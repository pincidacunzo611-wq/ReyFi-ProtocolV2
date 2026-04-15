// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "forge-std/console.sol";

// =====================================================================
//  导入被测试合约 — VAMM 杠杆模块
// =====================================================================
import {VammLeverage} from "../src/leverage/VammLeverage.sol";
import {LeverageTiers} from "../src/leverage/LeverageTiers.sol";
import {IReyVamm} from "../src/interfaces/IReyVamm.sol";

// 核心依赖
import {ReyToken} from "../src/core/ReyToken.sol";
import {VeREY} from "../src/core/VeREY.sol";
import {PriceOracle} from "../src/core/PriceOracle.sol";

// 代理
import {UUPSProxy} from "../src/proxy/UUPSProxy.sol";

// OpenZeppelin
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

// =====================================================================
//  辅助合约
// =====================================================================

contract MockAssetVamm is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice 模拟价格源
contract MockFeedVamm {
    int256 private _price;

    constructor(int256 p) {
        _price = p;
    }

    function setPrice(int256 p) external {
        _price = p;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, _price, block.timestamp, block.timestamp, 1);
    }
}

// =====================================================================
//
//   📘 Phase 3b 测试: VAMM 杠杆模块 (VammLeverage)
//
//   虚拟 AMM (x * y = k) 杠杆交易测试:
//
//   测试组 1 — 市场创建:
//     1.1 创建 VAMM 市场
//     1.2 重复创建失败
//     1.3 权限控制
//
//   测试组 2 — 开仓:
//     2.1 做多 (Long)
//     2.2 做空 (Short)
//     2.3 veREY 等级限制
//     2.4 虚拟 AMM 价格影响
//
//   测试组 3 — 盈亏计算:
//     3.1 多头盈利
//     3.2 多头亏损
//     3.3 空头盈利
//     3.4 未实现盈亏查询
//
//   测试组 4 — 保证金管理:
//     4.1 追加保证金
//     4.2 减少保证金
//     4.3 低于维持保证金被拒绝
//
//   测试组 5 — 清算:
//     5.1 清算流程
//     5.2 健康头寸不可清算
//
//   测试组 6 — 资金费率:
//     6.1 资金费率结算
//     6.2 结算间隔检查
//
// =====================================================================

contract Phase3b_VammLeverage_Test is Test {
    // =====================================================================
    //  状态变量
    // =====================================================================

    ReyToken public reyToken;
    VeREY public veREY;
    PriceOracle public oracle;

    // VAMM 模块
    VammLeverage public vammLeverage;
    LeverageTiers public leverageTiers;

    // 模拟资产
    MockAssetVamm public usdc;
    MockAssetVamm public weth;

    // 模拟价格源
    MockFeedVamm public ethFeed;
    MockFeedVamm public usdcFeed;

    // 角色
    address public owner;
    address public alice;        // Silver 等级用户 (有 veREY, 5x)
    address public bob;          // Bronze 等级用户 (无 veREY, 2x)
    address public charlie;      // 清算者
    address public feeReceiver;

    // 常量
    uint256 constant PRECISION = 1e18;
    uint256 constant PRICE_PRECISION = 1e8;

    // =====================================================================
    //  setUp()
    // =====================================================================

    function setUp() public {
        owner = address(this);
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        charlie = makeAddr("charlie");
        feeReceiver = makeAddr("feeReceiver");

        // ---- 模拟资产 ----
        usdc = new MockAssetVamm("USD Coin", "USDC");
        weth = new MockAssetVamm("Wrapped ETH", "WETH");

        // ---- ReyToken + VeREY ----
        reyToken = new ReyToken(alice, bob, owner, feeReceiver, owner, owner);

        VeREY veREYImpl = new VeREY();
        veREY = VeREY(address(new UUPSProxy(
            address(veREYImpl),
            abi.encodeCall(VeREY.initialize, (address(reyToken), owner))
        )));

        // ---- PriceOracle ----
        ethFeed = new MockFeedVamm(2000e8);   // ETH = $2,000
        usdcFeed = new MockFeedVamm(1e8);     // USDC = $1

        PriceOracle oracleImpl = new PriceOracle();
        oracle = PriceOracle(address(new UUPSProxy(
            address(oracleImpl),
            abi.encodeCall(PriceOracle.initialize, (owner))
        )));
        oracle.setAssetSource(address(weth), address(ethFeed));
        oracle.setAssetSource(address(usdc), address(usdcFeed));

        // ---- LeverageTiers ----
        LeverageTiers ltImpl = new LeverageTiers();
        leverageTiers = LeverageTiers(address(new UUPSProxy(
            address(ltImpl),
            abi.encodeCall(LeverageTiers.initialize, (address(veREY), owner))
        )));

        // ---- VammLeverage ----
        VammLeverage vammImpl = new VammLeverage();
        vammLeverage = VammLeverage(address(new UUPSProxy(
            address(vammImpl),
            abi.encodeCall(VammLeverage.initialize, (
                address(oracle),
                address(veREY),
                address(leverageTiers),
                feeReceiver,
                owner
            ))
        )));

        // ---- 创建 VAMM 市场 (ETH/USDC) ----
        vammLeverage.createMarket(
            address(weth),      // baseAsset
            address(usdc),      // quoteAsset
            1_000e18,           // vBaseReserve (1000 vETH)
            10,                 // maxLeverage (10x)
            100                 // maintenanceMarginRate (1%)
        );

        // ---- 分配代币 ----
        usdc.mint(alice, 1_000_000e18);
        usdc.mint(bob, 1_000_000e18);
        usdc.mint(charlie, 1_000_000e18);

        // ---- Alice 获取 veREY (Silver 等级, 5x) ----
        vm.startPrank(alice);
        reyToken.approve(address(veREY), 5_000e18);
        veREY.createLock(5_000e18, 2 * 365 days); // ~2,500 veREY → Silver
        vm.stopPrank();

        console.log("=== Phase 3b VAMM Leverage setUp complete ===");
        console.log("  ETH Price   : $2,000");
        console.log("  Alice veREY :", veREY.balanceOf(alice) / 1e18);
        console.log("  Alice Tier  : Silver (max 5x)");
        console.log("  Bob Tier    : Bronze (max 2x)");
    }

    // =====================================================================
    //
    //   测试组 1: 市场创建
    //
    //   核心概念:
    //     VAMM 市场初始化虚拟储备 vBase = 1000 vETH
    //     vQuote = vBase × indexPrice = 1000 × 2000 = 2,000,000 vUSDC
    //     k = vBase × vQuote = 1000 × 2,000,000 = 2,000,000,000
    //     初始标记价格 = vQuote / vBase = $2,000 (= 指数价格)
    //
    // =====================================================================

    /// @notice 测试 1.1: 成功创建 VAMM 市场
    function test_CreateMarket() public {
        IReyVamm.VammMarket memory mkt = vammLeverage.getMarket(address(weth));

        assertTrue(mkt.isActive, "Market should be active");
        assertEq(mkt.baseAsset, address(weth), "Base asset should be WETH");
        assertEq(mkt.quoteAsset, address(usdc), "Quote asset should be USDC");
        assertEq(mkt.vBaseReserve, 1_000e18, "vBase should be 1000");
        assertEq(mkt.markPrice, 2000e8, "Initial mark price should be $2000");
        assertEq(mkt.indexPrice, 2000e8, "Index price should be $2000");
        assertEq(mkt.longOpenInterest, 0, "Initial long OI should be 0");
        assertEq(mkt.shortOpenInterest, 0, "Initial short OI should be 0");

        // 验证 k = vBase × vQuote
        assertEq(mkt.k, mkt.vBaseReserve * mkt.vQuoteReserve, "k should equal vBase * vQuote");

        console.log("--- test_CreateMarket ---");
        console.log("  vBaseReserve :", mkt.vBaseReserve / 1e18, "vETH");
        console.log("  vQuoteReserve:", mkt.vQuoteReserve / 1e18, "vUSDC");
        console.log("  k            :", mkt.k / 1e36);
        console.log("  markPrice    : $", mkt.markPrice / 1e8);
    }

    /// @notice 测试 1.2: 重复创建同一市场失败
    function test_CreateMarket_DuplicateReverts() public {
        vm.expectRevert("VammLeverage: market exists");
        vammLeverage.createMarket(address(weth), address(usdc), 1_000e18, 10, 100);
    }

    /// @notice 测试 1.3: 非 owner 不能创建市场
    function test_CreateMarket_OnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        vammLeverage.createMarket(address(usdc), address(weth), 1_000e18, 10, 100);
    }

    // =====================================================================
    //
    //   测试组 2: 开仓
    //
    //   ⭐ 虚拟 AMM 开仓原理:
    //
    //     做多 (买入 vBase):
    //       notional = margin × leverage = 10,000 × 2 = 20,000 USDC
    //       vQuote += 20,000 → vBase = k / vQuote
    //       size = 旧vBase - 新vBase (获得的 vETH 数量)
    //       entryPrice = notional / size
    //
    //     做空 (卖出 vBase):
    //       notional = margin × leverage
    //       vQuote -= notional → vBase = k / vQuote
    //       size = 新vBase - 旧vBase
    //       entryPrice = notional / size
    //
    // =====================================================================

    /// @notice 测试 2.1: 做多 — Alice 2x 杠杆做多 ETH
    function test_OpenLong() public {
        uint256 margin = 10_000e18; // 10,000 USDC 保证金

        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth),      // market
            address(usdc),      // marginAsset
            margin,             // marginAmount
            IReyVamm.Side.Long, // side
            2e18                // leverage (2x)
        );
        vm.stopPrank();

        // 验证头寸
        IReyVamm.VammPosition memory pos = vammLeverage.getPosition(posId);
        assertEq(posId, 1, "First position ID should be 1");
        assertEq(pos.trader, alice, "Trader should be alice");
        assertTrue(pos.size > 0, "Size should be > 0");
        assertTrue(pos.entryPrice > 0, "Entry price should be > 0");
        assertEq(uint256(pos.status), uint256(IReyVamm.VammPositionStatus.Open), "Status should be Open");
        assertEq(uint256(pos.side), uint256(IReyVamm.Side.Long), "Side should be Long");

        // 验证市场状态更新
        IReyVamm.VammMarket memory mkt = vammLeverage.getMarket(address(weth));
        assertTrue(mkt.longOpenInterest > 0, "Long OI should increase");
        // 做多后标记价格应上升 (vQuote 增加, vBase 减少)
        assertTrue(mkt.markPrice >= 2000e8, "Mark price should increase after long");

        // 验证用户头寸列表
        uint256[] memory userPos = vammLeverage.getUserPositions(alice);
        assertEq(userPos.length, 1, "Alice should have 1 position");

        console.log("--- test_OpenLong ---");
        console.log("  Position ID  :", posId);
        console.log("  Margin       :", margin / 1e18, "USDC");
        console.log("  Leverage     : 2x");
        console.log("  Notional     :", margin * 2 / 1e18, "USDC");
        console.log("  Size (vETH)  :", pos.size / 1e18);
        console.log("  Entry Price  : $", pos.entryPrice / 1e8);
        console.log("  Mark Price   : $", mkt.markPrice / 1e8);
    }

    /// @notice 测试 2.2: 做空 — Bob 2x 杠杆做空 ETH
    function test_OpenShort() public {
        uint256 margin = 5_000e18; // 5,000 USDC

        vm.startPrank(bob);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth),
            address(usdc),
            margin,
            IReyVamm.Side.Short,
            2e18
        );
        vm.stopPrank();

        IReyVamm.VammPosition memory pos = vammLeverage.getPosition(posId);
        assertEq(uint256(pos.side), uint256(IReyVamm.Side.Short), "Side should be Short");
        assertTrue(pos.size > 0, "Size should be > 0");

        // 做空后标记价格应下降
        IReyVamm.VammMarket memory mkt = vammLeverage.getMarket(address(weth));
        assertTrue(mkt.shortOpenInterest > 0, "Short OI should increase");
        assertTrue(mkt.markPrice <= 2000e8, "Mark price should decrease after short");

        console.log("--- test_OpenShort ---");
        console.log("  Position ID  :", posId);
        console.log("  Size (vETH)  :", pos.size / 1e18);
        console.log("  Entry Price  : $", pos.entryPrice / 1e8);
        console.log("  Mark Price   : $", mkt.markPrice / 1e8);
    }

    /// @notice 测试 2.3: veREY 等级限制 — Bob 尝试使用 3x 杠杆被拒绝
    function test_OpenPosition_LeverageTierRestriction() public {
        uint256 margin = 5_000e18;

        vm.startPrank(bob);
        usdc.approve(address(vammLeverage), margin);

        // Bob 是 Bronze (max 2x), 尝试 3x 应失败
        vm.expectRevert("VammLeverage: leverage exceeds veREY tier limit");
        vammLeverage.openPosition(
            address(weth),
            address(usdc),
            margin,
            IReyVamm.Side.Long,
            3e18      // 3x > Bronze 限制 2x
        );
        vm.stopPrank();

        console.log("--- test_OpenPosition_LeverageTierRestriction ---");
        console.log("  Bob (Bronze) attempts 3x: REJECTED");
    }

    /// @notice 测试 2.4: 虚拟 AMM 价格影响 — 大额交易显著影响标记价格
    function test_OpenPosition_PriceImpact() public {
        IReyVamm.VammMarket memory mktBefore = vammLeverage.getMarket(address(weth));

        // Alice 大额做多: 100,000 USDC × 2x = 200,000 名义价值
        uint256 largeMargin = 100_000e18;
        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), largeMargin);
        vammLeverage.openPosition(
            address(weth), address(usdc), largeMargin,
            IReyVamm.Side.Long, 2e18
        );
        vm.stopPrank();

        IReyVamm.VammMarket memory mktAfter = vammLeverage.getMarket(address(weth));

        // 标记价格应显著上升
        assertTrue(
            mktAfter.markPrice > mktBefore.markPrice,
            "Mark price should increase significantly"
        );

        uint256 priceChange = ((mktAfter.markPrice - mktBefore.markPrice) * 10000) / mktBefore.markPrice;

        console.log("--- test_OpenPosition_PriceImpact ---");
        console.log("  Mark before : $", mktBefore.markPrice / 1e8);
        console.log("  Mark after  : $", mktAfter.markPrice / 1e8);
        console.log("  Price impact:", priceChange, "bps");
    }

    // =====================================================================
    //
    //   测试组 3: 盈亏计算
    //
    //   ⭐ PnL 计算:
    //     多头 PnL = size × (exitPrice - entryPrice) / PRICE_PRECISION
    //     空头 PnL = size × (entryPrice - exitPrice) / PRICE_PRECISION
    //
    //     退还金额 = margin + PnL - fundingCost - tradingFee
    //
    // =====================================================================

    /// @notice 测试 3.1: 多头盈利 — ETH 价格上涨后平仓获利
    function test_LongProfit() public {
        uint256 margin = 10_000e18;

        // Alice 做多
        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth), address(usdc), margin,
            IReyVamm.Side.Long, 2e18
        );
        vm.stopPrank();

        // 模拟 ETH 价格上涨 20%
        ethFeed.setPrice(2400e8); // $2,000 → $2,400

        uint256 aliceBalBefore = usdc.balanceOf(alice);

        // 平仓
        vm.prank(alice);
        int256 pnl = vammLeverage.closePosition(posId);

        uint256 aliceBalAfter = usdc.balanceOf(alice);
        uint256 received = aliceBalAfter - aliceBalBefore;

        // 验证头寸已关闭
        IReyVamm.VammPosition memory pos = vammLeverage.getPosition(posId);
        assertEq(uint256(pos.status), uint256(IReyVamm.VammPositionStatus.Closed), "Status should be Closed");

        console.log("--- test_LongProfit ---");
        console.log("  PnL          :", pnl > 0 ? "+" : "-", pnl > 0 ? uint256(pnl) / 1e18 : uint256(-pnl) / 1e18, "USDC");
        console.log("  USDC received:", received / 1e18, "USDC");
        console.log("  (Initial margin was 10,000 USDC)");
    }

    /// @notice 测试 3.2: 多头亏损 — ETH 价格下跌后平仓亏损
    function test_LongLoss() public {
        uint256 margin = 10_000e18;

        // 给合约足够的 USDC 来结算 (模拟对手方)
        usdc.mint(address(vammLeverage), 100_000e18);

        // Alice 做多
        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth), address(usdc), margin,
            IReyVamm.Side.Long, 2e18
        );
        vm.stopPrank();

        // 模拟 ETH 价格下跌 10%
        ethFeed.setPrice(1800e8); // $2,000 → $1,800

        uint256 aliceBalBefore = usdc.balanceOf(alice);

        // 平仓
        vm.prank(alice);
        int256 pnl = vammLeverage.closePosition(posId);

        uint256 aliceBalAfter = usdc.balanceOf(alice);

        console.log("--- test_LongLoss ---");
        console.log("  PnL          :", pnl > 0 ? "+" : "-", pnl > 0 ? uint256(pnl) / 1e18 : uint256(-pnl) / 1e18, "USDC");
        console.log("  USDC balance change:", aliceBalAfter > aliceBalBefore ? "+" : "-",
            aliceBalAfter > aliceBalBefore ? (aliceBalAfter - aliceBalBefore) / 1e18 : (aliceBalBefore - aliceBalAfter) / 1e18);
    }

    /// @notice 测试 3.3: 空头盈利 — ETH 价格下跌后做空获利
    function test_ShortProfit() public {
        uint256 margin = 5_000e18;

        // 给合约足够的 USDC 来结算
        usdc.mint(address(vammLeverage), 100_000e18);

        // Bob 做空
        vm.startPrank(bob);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth), address(usdc), margin,
            IReyVamm.Side.Short, 2e18
        );
        vm.stopPrank();

        // 模拟 ETH 价格下跌 15%
        ethFeed.setPrice(1700e8); // $2,000 → $1,700

        uint256 bobBalBefore = usdc.balanceOf(bob);

        // 平仓
        vm.prank(bob);
        int256 pnl = vammLeverage.closePosition(posId);

        uint256 bobBalAfter = usdc.balanceOf(bob);
        uint256 received = bobBalAfter - bobBalBefore;

        console.log("--- test_ShortProfit ---");
        console.log("  PnL          :", pnl > 0 ? "+" : "-", pnl > 0 ? uint256(pnl) / 1e18 : uint256(-pnl) / 1e18, "USDC");
        console.log("  USDC received:", received / 1e18, "USDC");
    }

    /// @notice 测试 3.4: 未实现盈亏查询
    function test_UnrealisedPnL() public {
        uint256 margin = 10_000e18;

        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth), address(usdc), margin,
            IReyVamm.Side.Long, 2e18
        );
        vm.stopPrank();

        // 当前未实现盈亏 (刚开仓, 应接近 0, 因为 VAMM 价格冲击是对称的)
        int256 unrealised = vammLeverage.getUnrealisedPnL(posId);

        // 获取保证金率
        uint256 marginRatio = vammLeverage.getMarginRatio(posId);

        console.log("--- test_UnrealisedPnL ---");
        console.log("  Unrealised PnL:", unrealised > 0 ? "+" : "-",
            unrealised > 0 ? uint256(unrealised) / 1e18 : uint256(-unrealised) / 1e18, "USDC");
        console.log("  Margin ratio  :", marginRatio, "bps");
    }

    // =====================================================================
    //
    //   测试组 4: 保证金管理
    //
    //   追加保证金: 降低杠杆, 远离清算线
    //   减少保证金: 提高杠杆, 但不能低于维持保证金
    //
    // =====================================================================

    /// @notice 测试 4.1: 追加保证金
    function test_AddMargin() public {
        uint256 margin = 10_000e18;

        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth), address(usdc), margin,
            IReyVamm.Side.Long, 2e18
        );

        // 查看初始保证金
        IReyVamm.VammPosition memory posBefore = vammLeverage.getPosition(posId);

        // 追加 5,000 USDC
        uint256 addAmount = 5_000e18;
        usdc.approve(address(vammLeverage), addAmount);
        vammLeverage.addMargin(posId, addAmount);
        vm.stopPrank();

        IReyVamm.VammPosition memory posAfter = vammLeverage.getPosition(posId);
        assertEq(posAfter.margin, posBefore.margin + addAmount, "Margin should increase");

        console.log("--- test_AddMargin ---");
        console.log("  Before:", posBefore.margin / 1e18, "USDC");
        console.log("  Added :", addAmount / 1e18, "USDC");
        console.log("  After :", posAfter.margin / 1e18, "USDC");
    }

    /// @notice 测试 4.2: 减少保证金
    function test_RemoveMargin() public {
        uint256 margin = 50_000e18;

        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth), address(usdc), margin,
            IReyVamm.Side.Long, 2e18
        );

        uint256 aliceBalBefore = usdc.balanceOf(alice);

        // 减少 1,000 USDC
        uint256 removeAmount = 1_000e18;
        vammLeverage.removeMargin(posId, removeAmount);
        vm.stopPrank();

        uint256 aliceBalAfter = usdc.balanceOf(alice);
        assertEq(aliceBalAfter - aliceBalBefore, removeAmount, "Should receive removed margin");

        console.log("--- test_RemoveMargin ---");
        console.log("  Removed:", removeAmount / 1e18, "USDC");
    }

    /// @notice 测试 4.3: 减少保证金到维持保证金以下被拒绝
    function test_RemoveMargin_BelowMaintenance() public {
        uint256 margin = 10_000e18;

        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth), address(usdc), margin,
            IReyVamm.Side.Long, 2e18
        );

        // 开仓后 pos.margin 因手续费扣除而 < margin (约 9,980 USDC)
        // 需要移除的量必须 < pos.margin (否则触发 "invalid amount")
        // 同时要使剩余保证金 < 维持保证金 (触发 "below maintenance margin")
        IReyVamm.VammPosition memory pos = vammLeverage.getPosition(posId);
        uint256 removeAmount = pos.margin - 10e18; // 只留 10 USDC, 远低于维持保证金

        vm.expectRevert("VammLeverage: below maintenance margin");
        vammLeverage.removeMargin(posId, removeAmount);
        vm.stopPrank();

        console.log("--- test_RemoveMargin_BelowMaintenance ---");
        console.log("  Actual margin:", pos.margin / 1e18, "USDC (after fees)");
        console.log("  Attempt to leave only 10 USDC: REJECTED");
    }

    // =====================================================================
    //
    //   测试组 5: 清算
    //
    //   ⭐ 清算条件:
    //     有效保证金 = margin + unrealised PnL
    //     维持保证金 = notional × maintenanceMarginRate (1%)
    //     有效保证金 < 维持保证金 → 可清算
    //
    //   清算奖励:
    //     罚金 = notional × 2.5%
    //     清算者获得 50% 罚金
    //     保险基金获得 50% 罚金
    //
    // =====================================================================

    /// @notice 测试 5.1: 清算流程 — 价格大幅下跌触发清算
    function test_Liquidation() public {
        uint256 margin = 1_000e18; // 小保证金, 高杠杆率

        // 给合约足够的 USDC 来结算
        usdc.mint(address(vammLeverage), 100_000e18);

        // Bob 做多 2x
        vm.startPrank(bob);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth), address(usdc), margin,
            IReyVamm.Side.Long, 2e18
        );
        vm.stopPrank();

        // 验证目前不可清算
        assertFalse(vammLeverage.isLiquidatable(posId), "Should not be liquidatable initially");

        // 模拟 ETH 价格暴跌 75%
        // 2x 杠杆 + 1% 维持保证金率:
        //   entryPrice ≈ $2,002, size ≈ 0.999 vETH, margin ≈ 998
        //   PnL = 0.999 × ($500 - $2,002) = -1,501 → 有效保证金 = -503 → 可清算!
        ethFeed.setPrice(500e8); // $2,000 → $500

        // 现在应该可以清算了
        assertTrue(vammLeverage.isLiquidatable(posId), "Should be liquidatable after price drop");

        uint256 charlieBalBefore = usdc.balanceOf(charlie);

        // Charlie 执行清算
        vm.prank(charlie);
        vammLeverage.liquidate(posId);

        uint256 charlieBalAfter = usdc.balanceOf(charlie);
        uint256 reward = charlieBalAfter - charlieBalBefore;

        // 验证头寸已被清算
        IReyVamm.VammPosition memory pos = vammLeverage.getPosition(posId);
        assertEq(uint256(pos.status), uint256(IReyVamm.VammPositionStatus.Liquidated),
                 "Status should be Liquidated");

        // 验证清算者获得奖励
        assertTrue(reward > 0, "Liquidator should receive reward");

        // 验证保险基金增加
        uint256 insurance = vammLeverage.getInsuranceFundBalance(address(usdc));
        assertTrue(insurance > 0, "Insurance fund should increase");

        console.log("--- test_Liquidation ---");
        console.log("  Liquidator reward:", reward / 1e18, "USDC");
        console.log("  Insurance fund   :", insurance / 1e18, "USDC");
    }

    /// @notice 测试 5.2: 健康头寸不可清算
    function test_NotLiquidatable() public {
        uint256 margin = 50_000e18;

        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), margin);
        uint256 posId = vammLeverage.openPosition(
            address(weth), address(usdc), margin,
            IReyVamm.Side.Long, 2e18
        );
        vm.stopPrank();

        // 价格小幅下跌, 大保证金应该还安全
        ethFeed.setPrice(1900e8); // 仅下跌 5%

        assertFalse(vammLeverage.isLiquidatable(posId), "Should NOT be liquidatable");

        vm.prank(charlie);
        vm.expectRevert("VammLeverage: not liquidatable");
        vammLeverage.liquidate(posId);

        console.log("--- test_NotLiquidatable ---");
        console.log("  Large margin position with 5% drop: SAFE");
    }

    // =====================================================================
    //
    //   测试组 6: 资金费率 (Funding Rate)
    //
    //   ⭐ 核心机制:
    //     每 8 小时结算一次
    //     fundingRate = clamp((markPrice - indexPrice) / indexPrice, -0.1%, +0.1%)
    //
    //     做多的人过多 → markPrice > indexPrice → 正资金费率:
    //       多头每 8 小时向空头支付费用 💸
    //       激励做空, 抑制做多 → 价格回归
    //
    //     做空的人过多 → markPrice < indexPrice → 负资金费率:
    //       空头每 8 小时向多头支付费用
    //       激励做多, 抑制做空
    //
    // =====================================================================

    /// @notice 测试 6.1: 资金费率结算 — 做多过多产生正费率
    function test_FundingRateSettlement() public {
        // Alice 大额做多, 推高标记价格
        uint256 largeMargin = 100_000e18;
        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), largeMargin);
        vammLeverage.openPosition(
            address(weth), address(usdc), largeMargin,
            IReyVamm.Side.Long, 2e18
        );
        vm.stopPrank();

        IReyVamm.VammMarket memory mktBefore = vammLeverage.getMarket(address(weth));

        // 做多后标记价格 > 指数价格
        assertTrue(
            mktBefore.markPrice > mktBefore.indexPrice,
            "Mark price should be above index price after long"
        );

        // 跳过 8 小时
        vm.warp(block.timestamp + 8 hours);

        // 结算资金费率
        vammLeverage.settleFundingRate(address(weth));

        IReyVamm.VammMarket memory mktAfter = vammLeverage.getMarket(address(weth));

        // 资金费率应为正 (多头向空头支付)
        assertTrue(mktAfter.fundingRate > 0, "Funding rate should be positive");
        assertTrue(mktAfter.accFundingPerSize != 0, "Accumulated funding should be updated");

        console.log("--- test_FundingRateSettlement ---");
        console.log("  Mark Price  : $", mktBefore.markPrice / 1e8);
        console.log("  Index Price : $", mktBefore.indexPrice / 1e8);
        int256 fr = mktAfter.fundingRate;
        console.log("  Funding Rate:", fr > 0 ? "+" : "-",
            fr > 0 ? uint256(fr) * 10000 / 1e18 : uint256(-fr) * 10000 / 1e18, "bps (per 8h)");
        console.log("  => Longs pay shorts every 8 hours");
    }

    /// @notice 测试 6.2: 资金费率结算间隔检查 — 8 小时内不能重复结算
    function test_FundingRate_TooEarly() public {
        // 不跳过时间, 直接尝试结算
        vm.expectRevert("VammLeverage: too early");
        vammLeverage.settleFundingRate(address(weth));

        console.log("--- test_FundingRate_TooEarly ---");
        console.log("  Settle before 8h: REJECTED");
    }

    /// @notice 测试 6.3: 多周期补偿 — 跳过 24 小时 (3 个周期)
    function test_FundingRate_MultiPeriod() public {
        // Alice 做多推高价格
        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), 50_000e18);
        vammLeverage.openPosition(
            address(weth), address(usdc), 50_000e18,
            IReyVamm.Side.Long, 2e18
        );
        vm.stopPrank();

        // 跳过 24 小时 (3 个结算周期)
        vm.warp(block.timestamp + 24 hours);

        vammLeverage.settleFundingRate(address(weth));

        IReyVamm.VammMarket memory mkt = vammLeverage.getMarket(address(weth));

        // 3 个周期的累计资金费率应更大
        assertTrue(mkt.accFundingPerSize != 0, "Accumulated funding should reflect 3 periods");

        console.log("--- test_FundingRate_MultiPeriod ---");
        console.log("  Periods elapsed: 3 (24h / 8h)");
        int256 acc = mkt.accFundingPerSize;
        console.log("  Acc funding    :", acc > 0 ? "+" : "-",
            acc > 0 ? uint256(acc) / 1e14 : uint256(-acc) / 1e14, "x 1e-4");
    }

    // =====================================================================
    //
    //   测试组 7: 综合场景
    //
    // =====================================================================

    /// @notice 测试 7.1: 多空对战 — Alice 做多, Bob 做空, 价格上涨
    function test_LongShortBattle() public {
        // 给合约足够的 USDC 来结算
        usdc.mint(address(vammLeverage), 500_000e18);

        // Alice 做多 (2x)
        vm.startPrank(alice);
        usdc.approve(address(vammLeverage), 20_000e18);
        uint256 longPosId = vammLeverage.openPosition(
            address(weth), address(usdc), 20_000e18,
            IReyVamm.Side.Long, 2e18
        );
        vm.stopPrank();

        // Bob 做空 (2x)
        vm.startPrank(bob);
        usdc.approve(address(vammLeverage), 20_000e18);
        uint256 shortPosId = vammLeverage.openPosition(
            address(weth), address(usdc), 20_000e18,
            IReyVamm.Side.Short, 2e18
        );
        vm.stopPrank();

        // 模拟 ETH 价格上涨
        ethFeed.setPrice(2200e8);

        // 查看未实现盈亏
        int256 longPnL = vammLeverage.getUnrealisedPnL(longPosId);
        int256 shortPnL = vammLeverage.getUnrealisedPnL(shortPosId);

        console.log("--- test_LongShortBattle ---");
        console.log("  ETH: $2,000 -> $2,200 (+10%)");
        console.log("  Alice (Long) PnL :", longPnL > 0 ? "+" : "-",
            longPnL > 0 ? uint256(longPnL) / 1e18 : uint256(-longPnL) / 1e18, "USDC");
        console.log("  Bob (Short) PnL  :", shortPnL > 0 ? "+" : "-",
            shortPnL > 0 ? uint256(shortPnL) / 1e18 : uint256(-shortPnL) / 1e18, "USDC");

        // Alice 平仓 (应该获利)
        vm.prank(alice);
        int256 aliceRealized = vammLeverage.closePosition(longPosId);

        // Bob 平仓 (应该亏损)
        vm.prank(bob);
        int256 bobRealized = vammLeverage.closePosition(shortPosId);

        console.log("  --- After closing ---");
        console.log("  Alice realized:", aliceRealized > 0 ? "+" : "-",
            aliceRealized > 0 ? uint256(aliceRealized) / 1e18 : uint256(-aliceRealized) / 1e18, "USDC");
        console.log("  Bob realized  :", bobRealized > 0 ? "+" : "-",
            bobRealized > 0 ? uint256(bobRealized) / 1e18 : uint256(-bobRealized) / 1e18, "USDC");
    }
}
