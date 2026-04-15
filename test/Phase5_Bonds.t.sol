// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "forge-std/console.sol";

// =====================================================================
//  导入被测试合约
// =====================================================================
import {BondNFT} from "../src/bonds/BondNFT.sol";
import {BondPricer} from "../src/bonds/BondPricer.sol";
import {BondFactory} from "../src/bonds/BondFactory.sol";
import {IReyBonds} from "../src/interfaces/IReyBonds.sol";

// 导入核心依赖 (VeREY 用于优先认购窗口)
import {VeREY} from "../src/core/VeREY.sol";
import {ReyToken} from "../src/core/ReyToken.sol";

// 代理合约 (UUPS 模式部署)
import {UUPSProxy} from "../src/proxy/UUPSProxy.sol";

// OpenZeppelin 基础
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

// =====================================================================
//  辅助合约: 模拟稳定币 (USDC, 18 位精度简化版)
// =====================================================================
/// @notice 测试用 ERC20 代币，方便 mint 任意数量
contract MockUSDC is ERC20 {
    constructor() ERC20("Mock USDC", "USDC") {}

    /// @notice 任何人都可以 mint (仅测试环境!)
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

// =====================================================================
//
//   📘 Phase 5 测试 Part A: 债券模块 (Bonds)
//
//   测试覆盖:
//     1. BondPricer  — 债券定价公式验证
//     2. BondNFT     — 债券 NFT 铸造与权限
//     3. BondFactory — 完整债券生命周期 (创建系列 → 购买 → 赎回)
//     4. 协议债券资金分配 (POL/金库/安全基金)
//     5. veREY 优先认购窗口
//
// =====================================================================

contract Phase5_Bonds_Test is Test {

    // =====================================================================
    //  状态变量 — 所有被测试的合约实例
    // =====================================================================

    // --- 核心代币 ---
    ReyToken public reyToken;       // REY ERC-20 原生代币
    MockUSDC public usdc;           // 模拟 USDC 稳定币

    // --- VeREY (投票托管) ---
    VeREY public veREY;             // veREY 实现合约
    VeREY public veREYProxy;        // veREY 代理 (用户交互的地址)

    // --- 债券模块 ---
    BondPricer public bondPricer;   // 债券定价器
    BondNFT public bondNFT;         // 债券 NFT
    BondFactory public bondFactory;     // 债券工厂 (实现合约)
    BondFactory public bondFactoryProxy; // 债券工厂 (代理, 用户交互)

    // --- 测试角色地址 ---
    address public owner;           // 协议管理员 (模拟 TimeLock)
    address public alice;           // 普通用户 A (有 veREY, 可在优先窗口购买)
    address public bob;             // 普通用户 B (无 veREY)
    address public charlie;         // 普通用户 C

    // --- 协议地址 ---
    address public polManager;      // POL 管理合约地址
    address public treasury;        // 协议金库地址
    address public safetyFund;      // 安全基金地址

    // =====================================================================
    //  setUp() — 每个测试函数执行前自动调用
    //
    //  部署顺序:
    //    1. 设置测试角色地址
    //    2. 部署 ReyToken (不可变, 直接部署)
    //    3. 部署 VeREY (UUPS 代理模式)
    //    4. 部署 USDC (模拟稳定币)
    //    5. 部署 BondPricer (无状态, 直接部署)
    //    6. 部署 BondFactory (UUPS 代理)
    //    7. 部署 BondNFT (不可变, bondFactory = 代理地址)
    //    8. 重新初始化 BondFactory (需要 BondNFT 地址)
    //    9. 给测试用户分配代币
    // =====================================================================
    function setUp() public {
        // ---- 1. 设置测试角色 ----
        owner = address(this);  // 测试合约自身作为 owner
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        charlie = makeAddr("charlie");
        polManager = makeAddr("polManager");  // 模拟 POL 合约地址
        treasury = makeAddr("treasury");
        safetyFund = makeAddr("safetyFund");

        // ---- 2. 部署 ReyToken ----
        // ReyToken 是不可变合约, 构造函数一次性铸造所有代币到各钱包
        reyToken = new ReyToken(
            alice,          // 40% 社区激励 (这里给 alice 方便测试)
            bob,            // 18% 团队
            charlie,        // 15% 生态
            treasury,       // 12% 债券储备
            polManager,     // 10% 初始流动性
            safetyFund      //  5% 安全基金
        );

        // ---- 3. 部署 VeREY (UUPS 代理) ----
        // 步骤 a: 部署实现合约
        veREY = new VeREY();
        // 步骤 b: 部署代理, 并在代理中调用 initialize
        UUPSProxy veREYProxyContract = new UUPSProxy(
            address(veREY),
            abi.encodeCall(VeREY.initialize, (address(reyToken), owner))
        );
        // 步骤 c: 将代理地址转型为 VeREY 接口
        veREYProxy = VeREY(address(veREYProxyContract));

        // ---- 4. 部署 USDC ----
        usdc = new MockUSDC();

        // ---- 5. 部署 BondPricer ----
        bondPricer = new BondPricer();

        // ---- 6+7+8. 部署 BondFactory + BondNFT ----
        // 这里有鸡生蛋问题: BondNFT 构造函数需要 bondFactory 地址,
        // 但 BondFactory 初始化又需要 BondNFT 地址。
        //
        // 解法: 先部署 BondFactory 代理(不初始化), 用代理地址部署 BondNFT,
        //        再初始化 BondFactory。
        //
        // 但我们用 Foundry 简化: 先计算出代理地址, 或者分步初始化。
        // 这里的简化方案: 直接部署并用两步法。

        // 部署 BondFactory 实现
        bondFactory = new BondFactory();

        // 先用一个临时地址部署代理 (不初始化, 稍后手动初始化)
        // 注: 实际上 UUPS 需要在构造时初始化。我们换个方式:
        // 部署代理时传入 bondNFT = address(1) 临时占位
        // 实际做法: 使用 vm.computeCreateAddress 预计算

        // 部署 BondFactory 代理 (先用空初始化数据, 在 Foundry 里我们可以后续调 initialize)
        // 更优雅的做法: 我们知道 BondFactory 的 initialize 可以后调用
        // 但 UUPS 的 initializer 只能调用一次... 让我们换思路:
        // 先预计算 BondFactory 代理地址 → 部署 BondNFT → 然后部署 BondFactory 代理
        
        // 预计算下一个合约部署地址 (当前合约的 nonce)
        uint256 nonce = vm.getNonce(address(this));
        // BondFactory 代理将在 nonce+1 部署 (nonce 是 BondNFT)
        address predictedProxyAddr = vm.computeCreateAddress(address(this), nonce + 1);

        // 先部署 BondNFT, bondFactory = 预计算的代理地址
        bondNFT = new BondNFT(predictedProxyAddr);

        // 部署 BondFactory 代理, 地址应该匹配 predictedProxyAddr
        UUPSProxy bondFactoryProxyContract = new UUPSProxy(
            address(bondFactory),
            abi.encodeCall(BondFactory.initialize, (
                address(bondNFT),
                address(bondPricer),
                address(veREYProxy),
                polManager,
                treasury,
                safetyFund,
                owner
            ))
        );
        bondFactoryProxy = BondFactory(address(bondFactoryProxyContract));

        // 验证地址匹配
        assertEq(address(bondFactoryProxy), predictedProxyAddr, "Proxy address mismatch");
        assertEq(bondNFT.bondFactory(), address(bondFactoryProxy), "BondNFT factory mismatch");

        // ---- 9. 给测试用户分配代币 ----
        // 给 alice 铸造 USDC 用于购买债券
        usdc.mint(alice, 1_000_000e18);   // 100万 USDC
        usdc.mint(bob, 500_000e18);       // 50万 USDC
        usdc.mint(charlie, 200_000e18);

        // 同时向 BondFactory 提供足够的 USDC 用于支付利息
        // (实际协议中利息来自金库策略收益; 测试中直接铸造)
        usdc.mint(address(bondFactoryProxy), 500_000e18);

        // ---- 10. Alice 锁定 REY 获得 veREY (用于优先认购测试) ----
        // Alice 有 40% = 400,000,000 REY
        // 锁定 100,000 REY, 锁定 2 年
        vm.startPrank(alice);
        reyToken.approve(address(veREYProxy), 100_000e18);
        veREYProxy.createLock(100_000e18, 2 * 365 days);
        vm.stopPrank();

        console.log("=== setUp complete ===");
        console.log("Alice veREY balance:", veREYProxy.balanceOf(alice));
        console.log("Bob   veREY balance:", veREYProxy.balanceOf(bob));
    }

    // =====================================================================
    //
    //   🧮 测试组 1: BondPricer (债券定价器) 公式验证
    //
    //   核心公式:
    //     到期收益 = 本金 + 利息
    //     利息 = 本金 × 年化利率(基点) × 天数 / (10000 × 365)
    //
    //   用人话说:
    //     你存了 10000 USDC 买债券, 年化 5%, 期限 90 天
    //     利息 = 10000 × 500 × 90 / (10000 × 365) = 123.28 USDC
    //     到期你拿回: 10000 + 123.28 = 10123.28 USDC
    //
    // =====================================================================

    /// @notice 测试 1.1: 到期收益计算 — 基础场景
    /// @dev 公式: payout = principal + (principal × couponRate × maturityDays) / (10000 × 365)
    ///      中文: 到期收益 = 本金 + (本金 × 年化利率基点 × 锁定天数) / (10000 × 365天)
    function test_BondPricer_CalculatePayout_BasicScenario() public view {
        // ---- 场景: 稳定债券 ----
        // 本金: 10,000 USDC (10000e18)
        // 年化利率: 5% (500 基点)
        // 期限: 90 天

        uint256 principal = 10_000e18;    // 本金 10,000 USDC
        uint256 couponRate = 500;         // 年化 5% = 500 基点 (1基点 = 0.01%)
        uint256 maturityDays = 90;        // 锁定 90 天

        uint256 payout = bondPricer.calculatePayout(principal, couponRate, maturityDays);

        // ---- 手动验算 ----
        // interest = 10000e18 × 500 × 90 / (10000 × 365)
        //          = 10000e18 × 45000 / 3650000
        //          = 10000e18 × 0.012328...
        //          = 123.287671e18 (约 123.29 USDC)
        uint256 expectedInterest = (principal * couponRate * maturityDays) / (10000 * 365);
        uint256 expectedPayout = principal + expectedInterest;

        assertEq(payout, expectedPayout, "Payout calculation mismatch");

        console.log("--- test_BondPricer_CalculatePayout_BasicScenario ---");
        console.log("  [input]  principal (USDC):", principal / 1e18);
        console.log("  [input]  couponRate (bp) :", couponRate);
        console.log("  [input]  couponRate (%)  :", couponRate * 100 / 10000);
        console.log("  [input]  maturityDays    :", maturityDays);
        console.log("  [output] interest (USDC) :", expectedInterest / 1e18);
        console.log("  [output] payout   (USDC) :", payout / 1e18);
    }

    /// @notice 测试 1.2: 不同利率和期限的到期收益
    function test_BondPricer_CalculatePayout_MultipleScenarios() public view {
        console.log("--- test_BondPricer_CalculatePayout_MultipleScenarios ---");

        // 场景 A: LP 债券 — 高利率短期
        // 本金 50,000 USDC, 年化 15% (1500 bp), 期限 180 天
        {
            uint256 payoutA = bondPricer.calculatePayout(50_000e18, 1500, 180);
            // interest = 50000e18 × 1500 × 180 / (10000 × 365) = 3698.63 USDC
            uint256 principalA = 50_000e18;
            uint256 expectedA = principalA + (principalA * 1500 * 180) / (uint256(10000) * 365);
            assertEq(payoutA, expectedA);
            console.log("  Scenario A (LP Bond 15% 180d): payout =", payoutA / 1e18, "USDC");
        }

        // 场景 B: 增长债券 — 中等利率长期
        // 本金 100,000 USDC, 年化 10% (1000 bp), 期限 365 天
        {
            uint256 payoutB = bondPricer.calculatePayout(100_000e18, 1000, 365);
            // interest = 100000e18 × 1000 × 365 / (10000 × 365) = 10000 USDC (正好一年)
            uint256 principalB = 100_000e18;
            uint256 expectedB = principalB + 10_000e18; // 110,000 USDC
            assertEq(payoutB, expectedB);
            console.log("  Scenario B (Growth 10% 1yr) : payout =", payoutB / 1e18, "USDC");
        }
    }

    /// @notice 测试 1.3: 协议债券折扣价格计算
    /// @dev 公式: discountedPrice = marketPrice × (10000 - discountRate) / 10000
    ///      中文: 折扣价 = 市场价 × (1 - 折扣率)
    function test_BondPricer_CalculateDiscountPrice() public view {
        // 场景: REY 市场价 1.0 USDC, 折扣 10%
        uint256 marketPrice = 1e18;       // 1.0 USDC (1e18 精度)
        uint256 discountRate = 1000;      // 10% = 1000 基点

        uint256 price = bondPricer.calculateDiscountPrice(marketPrice, discountRate);

        // 预期: 1.0 × (10000 - 1000) / 10000 = 1.0 × 0.9 = 0.9 USDC
        uint256 expectedPrice = (marketPrice * (10000 - discountRate)) / 10000;
        assertEq(price, expectedPrice);
        assertEq(price, 0.9e18); // 0.9 USDC

        console.log("--- test_BondPricer_CalculateDiscountPrice ---");
        console.log("  Market price: 1.0 USDC");
        console.log("  Discount rate: 10%");
        console.log("  Discounted price:", price * 100 / 1e18, "/ 100 USDC");
    }

    /// @notice 测试 1.4: 应计利息计算 (用于二级市场定价)
    /// @dev 公式: accrued = principal × couponRate × elapsedDays / (10000 × 365)
    ///      中文: 已产生利息 = 本金 × 年化利率 × 已过天数 / (10000 × 365)
    ///      场景: 债券购买 45 天后, 想在二级市场出售, 需知道已产生多少利息
    function test_BondPricer_CalculateAccruedInterest() public view {
        uint256 principal = 10_000e18;
        uint256 couponRate = 500;           // 5%
        uint256 purchaseDate = 1000;        // 购买时间
        uint256 currentTime = 1000 + 45 days; // 45 天后

        uint256 accrued = bondPricer.calculateAccruedInterest(
            principal, couponRate, purchaseDate, currentTime
        );

        // 预期: 10000e18 × 500 × 45 / (10000 × 365) = 61.64 USDC
        uint256 expected = (principal * couponRate * 45) / (10000 * 365);
        assertEq(accrued, expected);

        console.log("--- test_BondPricer_CalculateAccruedInterest ---");
        console.log("  45 days accrued interest:", accrued / 1e18, "USDC");
    }

    /// @notice 测试 1.5: 公允价值计算
    /// @dev 公式: fairValue = principal + accruedInterest
    ///      中文: 公允价值 = 本金 + 已产生利息
    ///      用途: 给债券 NFT 在二级市场提供参考价格
    function test_BondPricer_CalculateFairValue() public view {
        uint256 principal = 10_000e18;
        uint256 couponRate = 500;
        uint256 purchaseDate = 1000;
        uint256 maturityDate = 1000 + 90 days;
        uint256 halfwayTime = 1000 + 45 days;  // 正好走了一半

        // 半程的公允价值
        uint256 halfwayValue = bondPricer.calculateFairValue(
            principal, couponRate, purchaseDate, maturityDate, halfwayTime
        );

        // 半程应计利息 = 10000 × 500 × 45 / (10000 × 365)
        uint256 halfInterest = (principal * couponRate * 45) / (10000 * 365);
        assertEq(halfwayValue, principal + halfInterest);

        // 到期的公允价值 = 全额本息
        uint256 maturedValue = bondPricer.calculateFairValue(
            principal, couponRate, purchaseDate, maturityDate, maturityDate
        );

        uint256 fullInterest = (principal * couponRate * 90) / (10000 * 365);
        assertEq(maturedValue, principal + fullInterest);

        console.log("--- test_BondPricer_CalculateFairValue ---");
        console.log("  Halfway fair value (45d):", halfwayValue / 1e18, "USDC");
        console.log("  Matured  fair value (90d):", maturedValue / 1e18, "USDC");
    }

    // =====================================================================
    //
    //   🎨 测试组 2: BondNFT (债券 NFT — ERC-721)
    //
    //   关键概念:
    //     - 每张债券 = 一个 ERC-721 NFT (可转让, 可在二级市场交易)
    //     - 仅 BondFactory (授权铸造者) 可以铸造和标记赎回
    //     - 债券数据 (本金/利率/到期日等) 永久存储在链上
    //
    // =====================================================================

    /// @notice 测试 2.1: BondNFT 权限控制 — 非工厂不能铸造
    function test_BondNFT_OnlyFactoryCanMint() public {
        // 非 BondFactory 地址尝试铸造 → 应该 revert
        vm.expectRevert("BondNFT: caller is not BondFactory");
        bondNFT.mint(
            alice,            // to
            0,                // seriesId
            1000e18,          // principal
            500,              // couponRate
            block.timestamp + 90 days, // maturityDate
            BondNFT.BondTier.Stable,   // tier
            address(usdc)     // underlying
        );

        console.log("--- test_BondNFT_OnlyFactoryCanMint ---");
        console.log("  Correctly prevented non-factory mint");
    }

    // =====================================================================
    //
    //   🏭 测试组 3: BondFactory 完整生命周期
    //
    //   生命周期:
    //     ① DAO 创建债券系列 (createSeries)
    //        → 定义: 底层资产, 等级, 利率, 期限, 最大发行量
    //     ② 用户购买债券 (purchaseBond)
    //        → 转入 USDC → 铸造 BondNFT → 更新发行量
    //     ③ 用户等待到期
    //     ④ 用户赎回债券 (redeemBond)
    //        → 验证到期 → 计算收益 → 标记已赎回 → 转出本金+利息
    //
    // =====================================================================

    /// @notice 测试 3.1: 创建债券系列 + 购买 + 赎回 (完整流程)
    /// @dev 这是最核心的测试, 走完债券的整个生命周期
    function test_BondFactory_FullLifecycle() public {
        console.log("\n=== test_BondFactory_FullLifecycle ===");

        // ============ 步骤 1: DAO 创建稳定债券系列 ============
        // 参数: USDC 底层资产, Stable 等级, 5% 年化, 90 天, 最大发行 100万
        console.log("\n--- Step 1: Create Bond Series ---");

        uint256 seriesId = bondFactoryProxy.createSeries(
            address(usdc),              // 底层资产: USDC
            IReyBonds.BondTier.Stable,  // 等级: 稳定
            500,                        // 年化 5% = 500 基点
            90,                         // 期限 90 天
            1_000_000e18                // 最大发行量 100万 USDC
        );

        assertEq(seriesId, 0, "First series should be ID 0");
        assertEq(bondFactoryProxy.seriesCount(), 1, "Should have 1 series");

        IReyBonds.BondSeries memory series = bondFactoryProxy.getSeries(0);
        assertEq(series.underlying, address(usdc));
        assertEq(series.couponRate, 500);
        assertEq(series.maturityDays, 90);
        assertTrue(series.isActive);

        console.log("  Series ID:", seriesId);
        console.log("  Tier: Stable, Rate: 5%, Maturity: 90 days");
        console.log("  Max supply: 1,000,000 USDC");

        // ============ 步骤 2: 等待优先认购窗口结束, Bob 购买债券 ============
        // 注意: 前 24h 是 veREY 优先认购窗口, Bob 没有 veREY, 需要等窗口过去
        console.log("\n--- Step 2: Wait for priority window, Bob buys ---");

        // 跳过 24 小时 + 1 秒 (优先认购窗口)
        vm.warp(block.timestamp + 24 hours + 1);

        uint256 purchaseAmount = 10_000e18; // Bob 购买 10,000 USDC 面额债券

        vm.startPrank(bob);
        usdc.approve(address(bondFactoryProxy), purchaseAmount);
        uint256 bondId = bondFactoryProxy.purchaseBond(seriesId, purchaseAmount);
        vm.stopPrank();

        assertEq(bondId, 0, "First bond should be ID 0");

        // 验证债券 NFT 所有权
        assertEq(bondNFT.ownerOf(bondId), bob, "Bob should own the bond NFT");
        assertEq(bondNFT.balanceOf(bob), 1, "Bob should have 1 bond");

        // 验证债券数据
        IReyBonds.BondData memory bondData = bondFactoryProxy.getBondData(bondId);
        assertEq(bondData.principal, purchaseAmount);
        assertEq(bondData.couponRate, 500);
        assertFalse(bondData.isRedeemed);

        // 验证系列发行量更新
        series = bondFactoryProxy.getSeries(0);
        assertEq(series.totalIssued, purchaseAmount);

        console.log("  Bond ID:", bondId);
        console.log("  Principal:", purchaseAmount / 1e18, "USDC");
        console.log("  Maturity date:", bondData.maturityDate);
        console.log("  Series remaining:",
            bondFactoryProxy.remainingSupply(seriesId) / 1e18, "USDC");

        // ============ 步骤 3: 等待到期 ============
        console.log("\n--- Step 3: Wait for maturity (90 days) ---");

        // 跳过 90 天
        vm.warp(bondData.maturityDate);

        assertTrue(bondFactoryProxy.isMatured(bondId), "Bond should be matured");
        console.log("  Bond matured: true");

        // ============ 步骤 4: Bob 赎回债券 ============
        console.log("\n--- Step 4: Bob redeems bond ---");

        // 计算预期收益
        // payout = 10000 + 10000 × 500 × 90 / (10000 × 365) = 10123.28... USDC
        uint256 expectedPayout = bondPricer.calculatePayout(purchaseAmount, 500, 90);
        uint256 expectedInterest = expectedPayout - purchaseAmount;

        uint256 bobUsdcBefore = usdc.balanceOf(bob);

        vm.prank(bob);
        uint256 actualPayout = bondFactoryProxy.redeemBond(bondId);

        uint256 bobUsdcAfter = usdc.balanceOf(bob);

        assertEq(actualPayout, expectedPayout, "Payout amount mismatch");
        assertEq(bobUsdcAfter - bobUsdcBefore, expectedPayout, "USDC received mismatch");

        // 验证债券已标记为赎回
        bondData = bondFactoryProxy.getBondData(bondId);
        assertTrue(bondData.isRedeemed, "Bond should be redeemed");

        console.log("  Payout (principal + interest):", actualPayout / 1e18, "USDC");
        console.log("  Interest earned:", expectedInterest / 1e18, "USDC");
        console.log("  Bond redeemed: true");
    }

    // =====================================================================
    //
    //   🛡️ 测试组 4: veREY 优先认购窗口
    //
    //   机制:
    //     债券系列创建后的前 24 小时是 "优先认购窗口"
    //     只有持有 >= 1000 veREY 的用户才能在此窗口内购买
    //     24 小时后, 所有人都可以购买
    //
    //   目的:
    //     奖励 veREY 持有者 (锁定 REY 的忠实用户)
    //     让他们优先购买热门债券系列
    //
    // =====================================================================

    /// @notice 测试 4.1: 优先认购窗口 — veREY 持有者可以购买
    function test_BondFactory_PriorityWindow_VeREYHolderCanBuy() public {
        console.log("\n=== test_BondFactory_PriorityWindow_VeREYHolderCanBuy ===");

        // 创建债券系列
        uint256 seriesId = bondFactoryProxy.createSeries(
            address(usdc), IReyBonds.BondTier.Stable, 500, 90, 1_000_000e18
        );

        // 验证: 当前在优先认购窗口内 (24h 内)
        uint256 createdAt = bondFactoryProxy.seriesCreatedAt(seriesId);
        assertTrue(block.timestamp < createdAt + 24 hours, "Should be in priority window");

        // Alice 有 veREY → 可以购买
        uint256 aliceVeREY = veREYProxy.balanceOf(alice);
        console.log("  Alice veREY:", aliceVeREY / 1e18);
        assertTrue(aliceVeREY >= 1000e18, "Alice should have >= 1000 veREY");

        vm.startPrank(alice);
        usdc.approve(address(bondFactoryProxy), 5_000e18);
        uint256 bondId = bondFactoryProxy.purchaseBond(seriesId, 5_000e18);
        vm.stopPrank();

        assertEq(bondNFT.ownerOf(bondId), alice, "Alice should own the bond");
        console.log("  Alice bought bond in priority window: SUCCESS");
    }

    /// @notice 测试 4.2: 优先认购窗口 — 无 veREY 用户被拒绝
    function test_BondFactory_PriorityWindow_NonVeREYRejected() public {
        console.log("\n=== test_BondFactory_PriorityWindow_NonVeREYRejected ===");

        uint256 seriesId = bondFactoryProxy.createSeries(
            address(usdc), IReyBonds.BondTier.Stable, 500, 90, 1_000_000e18
        );

        // Bob 没有 veREY → 在优先窗口内被拒绝
        uint256 bobVeREY = veREYProxy.balanceOf(bob);
        assertEq(bobVeREY, 0, "Bob should have 0 veREY");

        vm.startPrank(bob);
        usdc.approve(address(bondFactoryProxy), 5_000e18);

        vm.expectRevert("BondFactory: priority window, need >= 1000 veREY");
        bondFactoryProxy.purchaseBond(seriesId, 5_000e18);
        vm.stopPrank();

        console.log("  Bob rejected in priority window (no veREY): CORRECT");
    }

    /// @notice 测试 4.3: 优先认购窗口结束后, 任何人可购买
    function test_BondFactory_AfterPriorityWindow_AnyoneCanBuy() public {
        console.log("\n=== test_BondFactory_AfterPriorityWindow_AnyoneCanBuy ===");

        uint256 seriesId = bondFactoryProxy.createSeries(
            address(usdc), IReyBonds.BondTier.Stable, 500, 90, 1_000_000e18
        );

        // 跳过 24 小时 (优先窗口结束)
        vm.warp(block.timestamp + 24 hours + 1);

        // Bob (无 veREY) 现在可以购买了
        vm.startPrank(bob);
        usdc.approve(address(bondFactoryProxy), 5_000e18);
        uint256 bondId = bondFactoryProxy.purchaseBond(seriesId, 5_000e18);
        vm.stopPrank();

        assertEq(bondNFT.ownerOf(bondId), bob);
        console.log("  Bob bought bond after priority window: SUCCESS");
    }

    // =====================================================================
    //
    //   💰 测试组 5: 协议债券资金分配
    //
    //   当购买 Protocol 类型的债券时, 用户支付的资金不是留在 BondFactory,
    //   而是立即按比例分配到三个地址:
    //
    //   ┌─── 用户支付 100,000 USDC ───┐
    //   │                             │
    //   │  50% → POL Manager          │ ← 用于添加 REY/USDC LP (协议自有流动性)
    //   │  30% → Treasury             │ ← 用于金库策略投资
    //   │  20% → Safety Fund          │ ← 用于安全储备
    //   │                             │
    //   └─────────────────────────────┘
    //
    //   公式:
    //     polAmount     = amount × polShare / 10000         = amount × 50%
    //     treasuryAmt   = amount × treasuryShare / 10000   = amount × 30%
    //     safetyAmount  = amount - polAmount - treasuryAmt = amount × 20%
    //
    // =====================================================================

    /// @notice 测试 5.1: 协议债券购买时资金正确分配
    function test_BondFactory_ProtocolBond_FundsDistribution() public {
        console.log("\n=== test_BondFactory_ProtocolBond_FundsDistribution ===");

        // 创建 Protocol 类型债券系列
        uint256 seriesId = bondFactoryProxy.createSeries(
            address(usdc),
            IReyBonds.BondTier.Protocol,  // 协议债券!
            800,                           // 8% 年化
            180,                           // 180 天
            5_000_000e18                   // 最大 500万
        );

        // 跳过优先认购窗口
        vm.warp(block.timestamp + 24 hours + 1);

        uint256 purchaseAmount = 100_000e18; // 10万 USDC

        // 记录分配前的余额
        uint256 polBefore = usdc.balanceOf(polManager);
        uint256 treasuryBefore = usdc.balanceOf(treasury);
        uint256 safetyBefore = usdc.balanceOf(safetyFund);

        vm.startPrank(bob);
        usdc.approve(address(bondFactoryProxy), purchaseAmount);
        bondFactoryProxy.purchaseBond(seriesId, purchaseAmount);
        vm.stopPrank();

        // 验证资金分配
        uint256 polReceived = usdc.balanceOf(polManager) - polBefore;
        uint256 treasuryReceived = usdc.balanceOf(treasury) - treasuryBefore;
        uint256 safetyReceived = usdc.balanceOf(safetyFund) - safetyBefore;

        // 计算预期:
        // polAmount     = 100000 × 5000 / 10000 = 50000 (50%)
        // treasuryAmt   = 100000 × 3000 / 10000 = 30000 (30%)
        // safetyAmount  = 100000 - 50000 - 30000 = 20000 (20%)
        uint256 expectedPol = (purchaseAmount * 5000) / 10000;
        uint256 expectedTreasury = (purchaseAmount * 3000) / 10000;
        uint256 expectedSafety = purchaseAmount - expectedPol - expectedTreasury;

        assertEq(polReceived, expectedPol, "POL received mismatch");
        assertEq(treasuryReceived, expectedTreasury, "Treasury received mismatch");
        assertEq(safetyReceived, expectedSafety, "Safety fund received mismatch");

        console.log("  Purchase amount:", purchaseAmount / 1e18, "USDC");
        console.log("  POL received   :", polReceived / 1e18, "USDC (50%)");
        console.log("  Treasury       :", treasuryReceived / 1e18, "USDC (30%)");
        console.log("  Safety fund    :", safetyReceived / 1e18, "USDC (20%)");
        console.log("  Total distributed:", (polReceived + treasuryReceived + safetyReceived) / 1e18);
    }

    // =====================================================================
    //
    //   ❌ 测试组 6: 边界条件和错误处理
    //
    // =====================================================================

    /// @notice 测试 6.1: 不能赎回未到期的债券
    function test_BondFactory_CannotRedeemBeforeMaturity() public {
        uint256 seriesId = bondFactoryProxy.createSeries(
            address(usdc), IReyBonds.BondTier.Stable, 500, 90, 1_000_000e18
        );
        vm.warp(block.timestamp + 24 hours + 1);

        vm.startPrank(bob);
        usdc.approve(address(bondFactoryProxy), 10_000e18);
        uint256 bondId = bondFactoryProxy.purchaseBond(seriesId, 10_000e18);

        // 尝试立即赎回 → 应失败
        vm.expectRevert("BondFactory: not matured yet");
        bondFactoryProxy.redeemBond(bondId);
        vm.stopPrank();
    }

    /// @notice 测试 6.2: 不能超过最大发行量
    function test_BondFactory_CannotExceedMaxSupply() public {
        // 创建最大发行量 1000 USDC 的系列
        uint256 seriesId = bondFactoryProxy.createSeries(
            address(usdc), IReyBonds.BondTier.Stable, 500, 90, 1_000e18
        );
        vm.warp(block.timestamp + 24 hours + 1);

        vm.startPrank(bob);
        usdc.approve(address(bondFactoryProxy), 2_000e18);

        // 超过最大发行量 → 应失败
        vm.expectRevert("BondFactory: exceeds max supply");
        bondFactoryProxy.purchaseBond(seriesId, 1_001e18);
        vm.stopPrank();
    }

    /// @notice 测试 6.3: 不能重复赎回
    function test_BondFactory_CannotDoubleRedeem() public {
        uint256 seriesId = bondFactoryProxy.createSeries(
            address(usdc), IReyBonds.BondTier.Stable, 500, 90, 1_000_000e18
        );
        vm.warp(block.timestamp + 24 hours + 1);

        vm.startPrank(bob);
        usdc.approve(address(bondFactoryProxy), 10_000e18);
        uint256 bondId = bondFactoryProxy.purchaseBond(seriesId, 10_000e18);
        vm.stopPrank();

        // 到期
        vm.warp(block.timestamp + 91 days);

        // 第一次赎回成功
        vm.prank(bob);
        bondFactoryProxy.redeemBond(bondId);

        // 第二次赎回失败
        vm.prank(bob);
        vm.expectRevert("BondFactory: already redeemed");
        bondFactoryProxy.redeemBond(bondId);
    }

    /// @notice 测试 6.4: 非 owner 不能创建系列
    function test_BondFactory_OnlyOwnerCanCreateSeries() public {
        vm.prank(alice);
        vm.expectRevert();
        bondFactoryProxy.createSeries(
            address(usdc), IReyBonds.BondTier.Stable, 500, 90, 1_000_000e18
        );
    }

    /// @notice 测试 6.5: 债券 NFT 可自由转让 (二级市场)
    function test_BondNFT_Transferable() public {
        console.log("\n=== test_BondNFT_Transferable ===");

        uint256 seriesId = bondFactoryProxy.createSeries(
            address(usdc), IReyBonds.BondTier.Growth, 1000, 180, 1_000_000e18
        );
        vm.warp(block.timestamp + 24 hours + 1);

        // Alice 购买
        vm.startPrank(alice);
        usdc.approve(address(bondFactoryProxy), 20_000e18);
        uint256 bondId = bondFactoryProxy.purchaseBond(seriesId, 20_000e18);

        // Alice 转让给 Charlie (模拟二级市场出售)
        bondNFT.transferFrom(alice, charlie, bondId);
        vm.stopPrank();

        assertEq(bondNFT.ownerOf(bondId), charlie, "Charlie should own the bond");
        console.log("  Bond transferred: Alice -> Charlie");

        // Charlie 等到到期后赎回
        vm.warp(block.timestamp + 181 days);

        vm.prank(charlie);
        uint256 payout = bondFactoryProxy.redeemBond(bondId);
        assertTrue(payout > 20_000e18, "Payout should include interest");
        console.log("  Charlie redeemed:", payout / 1e18, "USDC");
    }
}
