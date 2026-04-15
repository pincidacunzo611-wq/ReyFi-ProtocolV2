// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "forge-std/console.sol";

// =====================================================================
//  导入被测试合约 — Vault 模块
// =====================================================================
import {BaseVault} from "../src/vault/BaseVault.sol";
import {StrategyManager} from "../src/vault/StrategyManager.sol";
import {VaultFactory} from "../src/vault/VaultFactory.sol";
import {IReyVault} from "../src/interfaces/IReyVault.sol";

// Leverage 模块
import {LeverageTiers} from "../src/leverage/LeverageTiers.sol";
import {PositionManager} from "../src/leverage/PositionManager.sol";
import {IReyLeverage} from "../src/interfaces/IReyLeverage.sol";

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

contract MockAssetV is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice 模拟策略合约 (用于 BaseVault 测试)
contract MockStrategy {
    IERC20 public asset;
    uint256 public totalAllocated;

    constructor(address _asset) {
        asset = IERC20(_asset);
    }

    /// @notice 接收分配的资金 (BaseVault调用)
    function deposit(uint256 amount) external {
        totalAllocated += amount;
    }

    /// @notice 策略回撤资金 (BaseVault调用)
    function withdraw(uint256 amount) external returns (uint256) {
        uint256 actual = amount > totalAllocated ? totalAllocated : amount;
        totalAllocated -= actual;
        asset.transfer(msg.sender, actual);
        return actual;
    }

    /// @notice 模拟收割收益
    function harvest() external returns (uint256 gain, uint256 loss) {
        return (0, 0);
    }
}

/// @notice 模拟价格源
contract MockFeedV {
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
//   📘 Phase 3 测试: 金库模块 (ReyVault) + 杠杆模块 (ReyLeverage)
//
//   Part A — BaseVault (ERC-4626 风格金库):
//     1. 存款/取款: vToken 份额计算
//     2. 策略管理: 资金分配/回收
//     3. 费用收取: 管理费 + 绩效费
//     4. veREY 门槛: 不同层级的进入要求
//
//   Part B — VaultFactory:
//     5. 金库创建: 工厂模式批量部署
//     6. 金库矩阵: (资产 × 层级) 唯一性
//
//   Part C — LeverageTiers + PositionManager:
//     7. veREY 等级查询
//     8. 头寸生命周期管理
//
// =====================================================================

contract Phase3_VaultLeverage_Test is Test {
    // =====================================================================
    //  状态变量
    // =====================================================================

    ReyToken public reyToken;
    VeREY public veREY;
    PriceOracle public oracle;

    // Vault 模块
    BaseVault public vaultImpl;
    BaseVault public stableVault; // Stable 层级 (无 veREY 门槛)
    StrategyManager public strategyManager;
    VaultFactory public vaultFactory;

    // Leverage 模块
    LeverageTiers public leverageTiers;
    PositionManager public positionManager;

    // 模拟资产
    MockAssetV public usdc;
    MockAssetV public weth;

    // 模拟价格源
    MockFeedV public ethFeed;
    MockFeedV public usdcFeed;

    // 角色
    address public owner;
    address public alice;    // 有 veREY 的高级用户
    address public bob;      // 无 veREY 的普通用户
    address public feeReceiver;

    // =====================================================================
    //  setUp()
    // =====================================================================

    function setUp() public {
        owner = address(this);
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        feeReceiver = makeAddr("feeReceiver");

        // ---- 模拟资产 ----
        usdc = new MockAssetV("USD Coin", "USDC");
        weth = new MockAssetV("Wrapped ETH", "WETH");

        // ---- ReyToken + VeREY ----
        reyToken = new ReyToken(alice, bob, owner, feeReceiver, owner, owner);

        VeREY veREYImpl = new VeREY();
        veREY = VeREY(address(new UUPSProxy(
            address(veREYImpl),
            abi.encodeCall(VeREY.initialize, (address(reyToken), owner))
        )));

        // ---- PriceOracle ----
        ethFeed = new MockFeedV(2000e8);
        usdcFeed = new MockFeedV(1e8);

        PriceOracle oracleImpl = new PriceOracle();
        oracle = PriceOracle(address(new UUPSProxy(
            address(oracleImpl),
            abi.encodeCall(PriceOracle.initialize, (owner))
        )));
        oracle.setAssetSource(address(weth), address(ethFeed));
        oracle.setAssetSource(address(usdc), address(usdcFeed));

        // ---- BaseVault (Stable 层级, 无 veREY 门槛) ----
        vaultImpl = new BaseVault();
        stableVault = BaseVault(address(new UUPSProxy(
            address(vaultImpl),
            abi.encodeCall(BaseVault.initialize, (
                address(usdc),      // 底层资产: USDC
                address(veREY),     // veREY 合约
                feeReceiver,        // 手续费接收者
                IReyVault.VaultTier.Stable, // 层级: 稳定
                0,                  // minVeREY: 0 (无门槛)
                "ReyFi Stable USDC Vault",
                "rvUSDC-S",
                owner
            ))
        )));

        // ---- StrategyManager ----
        StrategyManager smImpl = new StrategyManager();
        strategyManager = StrategyManager(address(new UUPSProxy(
            address(smImpl),
            abi.encodeCall(StrategyManager.initialize, (1 hours, owner))
        )));

        // ---- VaultFactory ----
        VaultFactory vfImpl = new VaultFactory();
        vaultFactory = VaultFactory(address(new UUPSProxy(
            address(vfImpl),
            abi.encodeCall(VaultFactory.initialize, (
                address(vaultImpl),
                address(veREY),
                feeReceiver,
                owner
            ))
        )));

        // ---- LeverageTiers ----
        LeverageTiers ltImpl = new LeverageTiers();
        leverageTiers = LeverageTiers(address(new UUPSProxy(
            address(ltImpl),
            abi.encodeCall(LeverageTiers.initialize, (address(veREY), owner))
        )));

        // ---- PositionManager ----
        PositionManager pmImpl = new PositionManager();
        positionManager = PositionManager(address(new UUPSProxy(
            address(pmImpl),
            abi.encodeCall(PositionManager.initialize, (
                address(oracle),
                address(leverageTiers),
                owner
            ))
        )));

        // ---- 分配代币 ----
        usdc.mint(alice, 1_000_000e18);
        usdc.mint(bob, 1_000_000e18);
        weth.mint(alice, 100e18);

        console.log("=== Phase 3 Vault+Leverage setUp complete ===");
    }

    // =====================================================================
    //
    //   🏦 测试组 1: BaseVault (ERC-4626 风格金库)
    //
    //   核心概念:
    //     用户存入底层资产 (USDC) → 获得 vToken 份额 (rvUSDC-S)
    //     金库通过策略投资获取收益 → vToken 增值
    //     取款时按份额比例取回底层资产
    //
    //   ⭐ ERC-4626 核心公式:
    //
    //     1. 存款 → 份额计算:
    //        shares = assets × totalSupply / totalAssets
    //        空金库时: shares = assets (1:1)
    //
    //        中文: 份额 = 存入资产 × 已发行份额总量 / 金库总资产
    //
    //     2. 取款 → 资产计算:
    //        assets = shares × totalAssets / totalSupply
    //
    //        中文: 可取资产 = 份额 × 金库总资产 / 已发行份额总量
    //
    //     3. 每份价格 (PPS):
    //        pricePerShare = totalAssets × 1e18 / totalSupply
    //
    //        中文: 每份价格 = 金库总资产 / 总份额
    //        初始 PPS = 1.0, 有收益后 PPS > 1.0
    //
    //   示例:
    //     初始状态: totalAssets = 0, totalSupply = 0
    //     Alice 存入 10,000 USDC → 获得 10,000 rvUSDC (1:1)
    //
    //     策略盈利后: totalAssets = 11,000 (增加了 1,000)
    //                totalSupply = 10,000 (不变)
    //                PPS = 11,000/10,000 = 1.1
    //
    //     Bob 存入 10,000 USDC:
    //     shares = 10,000 × 10,000 / 11,000 = 9,090.9 rvUSDC
    //
    //     Alice 取出全部 10,000 rvUSDC:
    //     assets = 10,000 × 21,000 / 19,090.9 = 11,000 USDC (赚了 1,000!)
    //
    // =====================================================================

    /// @notice 测试 1.1: 首次存款 — 1:1 铸造 vToken
    function test_Vault_FirstDeposit_OneToOne() public {
        uint256 depositAmount = 10_000e18;

        vm.startPrank(alice);
        usdc.approve(address(stableVault), depositAmount);
        uint256 shares = stableVault.deposit(depositAmount, alice);
        vm.stopPrank();

        // 首次存款: shares = assets (1:1)
        assertEq(shares, depositAmount, "First deposit should mint 1:1 shares");

        // 验证 vToken 余额
        assertEq(stableVault.balanceOf(alice), shares, "Alice should hold vToken shares");

        // 验证金库总资产
        assertEq(stableVault.totalAssets(), depositAmount, "Total assets should equal deposit");

        // 验证每份价格 = 1.0 (1e18)
        uint256 pps = stableVault.pricePerShare();
        assertEq(pps, 1e18, "Initial PPS should be 1.0");

        console.log("--- test_Vault_FirstDeposit_OneToOne ---");
        console.log("  Deposited     :", depositAmount / 1e18, "USDC");
        console.log("  Shares minted :", shares / 1e18, "rvUSDC-S");
        console.log("  Price per share:", pps * 100 / 1e18, "% (100% = 1:1)");
    }

    /// @notice 测试 1.2: 份额转换公式正确性
    /// @dev 验证 convertToShares 和 convertToAssets 互为逆运算
    function test_Vault_SharesConversion() public {
        // Alice 存 100,000 USDC
        vm.startPrank(alice);
        usdc.approve(address(stableVault), 100_000e18);
        stableVault.deposit(100_000e18, alice);
        vm.stopPrank();

        // 验证转换函数
        uint256 sharesToCheck = 50_000e18;
        uint256 assetsFromShares = stableVault.convertToAssets(sharesToCheck);
        uint256 sharesBack = stableVault.convertToShares(assetsFromShares);

        assertEq(sharesBack, sharesToCheck, "convertToShares(convertToAssets(x)) should equal x");

        console.log("--- test_Vault_SharesConversion ---");
        console.log("  Input shares    :", sharesToCheck / 1e18);
        console.log("  Converted assets:", assetsFromShares / 1e18);
        console.log("  Back to shares  :", sharesBack / 1e18, "(should match input)");
    }

    /// @notice 测试 1.3: 取款 — 按份额比例取回
    function test_Vault_Redeem() public {
        uint256 depositAmount = 50_000e18;

        // Alice 存款
        vm.startPrank(alice);
        usdc.approve(address(stableVault), depositAmount);
        uint256 shares = stableVault.deposit(depositAmount, alice);

        uint256 balBefore = usdc.balanceOf(alice);

        // 取回全部
        uint256 assets = stableVault.redeem(shares, alice, alice);
        vm.stopPrank();

        uint256 balAfter = usdc.balanceOf(alice);
        assertEq(assets, depositAmount, "Should redeem full deposit amount");
        assertEq(balAfter - balBefore, depositAmount, "USDC balance should increase");
        assertEq(stableVault.balanceOf(alice), 0, "vToken balance should be 0");

        console.log("--- test_Vault_Redeem ---");
        console.log("  Redeemed:", shares / 1e18, "shares");
        console.log("  Got back:", assets / 1e18, "USDC");
    }

    // =====================================================================
    //
    //   💸 测试组 2: 金库费用机制
    //
    //   费用类型:
    //     1. 管理费 (Management Fee): 年化 2% (200 bps)
    //        按时间比例持续收取, 基于 totalAssets
    //        fee = totalAssets × 2% × elapsed / 1_year
    //
    //     2. 绩效费 (Performance Fee): 利润的 20% (2000 bps)
    //        仅当 PPS 超过历史高水位时收取
    //        fee = (PPS_now - PPS_hwm) × totalSupply × 20%
    //
    //   收取方式:
    //     通过增发 vToken 份额给 feeReceiver 实现
    //     这会稀释现有份额持有者, 等效于资产扣减
    //
    //   高水位 (High Water Mark):
    //     记录 PPS 的历史最高值
    //     只有超过此值的利润才收取绩效费
    //     防止: 亏损后反弹不收费 (保护用户)
    //
    // =====================================================================

    /// @notice 测试 2.1: 管理费收取
    /// @dev 公式: managementFee = totalAssets × 200bps × elapsed / (10000 × 365 days)
    function test_Vault_ManagementFee() public {
        uint256 depositAmount = 100_000e18;

        vm.startPrank(alice);
        usdc.approve(address(stableVault), depositAmount);
        stableVault.deposit(depositAmount, alice);
        vm.stopPrank();

        // 记录 feeReceiver 初始 vToken 余额
        uint256 feeSharesBefore = stableVault.balanceOf(feeReceiver);

        // 跳过 1 年
        vm.warp(block.timestamp + 365 days);

        // 触发费用收取
        stableVault.collectFees();

        uint256 feeSharesAfter = stableVault.balanceOf(feeReceiver);
        uint256 feeMinted = feeSharesAfter - feeSharesBefore;

        // 管理费 ≈ 100,000 × 2% = 2,000 USDC 等值的 vToken
        // 实际会稍有偏差 (因为份额稀释效应)
        assertTrue(feeMinted > 0, "Fee shares should be minted");

        console.log("--- test_Vault_ManagementFee ---");
        console.log("  Total assets    :", depositAmount / 1e18, "USDC");
        console.log("  TimeElapsed     : 1 year");
        console.log("  Fee rate        : 2% annual");
        console.log("  Fee shares minted:", feeMinted / 1e18, "rvUSDC-S");
    }

    // =====================================================================
    //
    //   🏗️ 测试组 3: VaultFactory (金库工厂)
    //
    //   核心概念:
    //     批量创建不同 (资产, 层级) 组合的金库
    //     确保每种组合只有一个金库
    //     自动设置 veREY 门槛:
    //       Stable     → 0 veREY (无门槛)
    //       Growth     → 1,000 veREY
    //       Aggressive → 10,000 veREY
    //
    // =====================================================================

    /// @notice 测试 3.1: 工厂创建金库
    function test_VaultFactory_CreateVault() public {
        address vault = vaultFactory.createVault(
            address(usdc),
            IReyVault.VaultTier.Stable,
            "ReyFi Stable USDC",
            "rvUSDC-S"
        );

        assertTrue(vault != address(0), "Vault should be created");
        assertEq(vaultFactory.vaultCount(), 1, "Should have 1 vault");

        // 通过 getter 查询
        address queried = vaultFactory.getVaultByAssetAndTier(address(usdc), IReyVault.VaultTier.Stable);
        assertEq(queried, vault, "Should find vault by asset+tier");

        console.log("--- test_VaultFactory_CreateVault ---");
        console.log("  Vault address:", vault);
        console.log("  Asset: USDC, Tier: Stable");
    }

    /// @notice 测试 3.2: 不能重复创建相同 (资产, 层级) 的金库
    function test_VaultFactory_NoDuplicate() public {
        vaultFactory.createVault(address(usdc), IReyVault.VaultTier.Stable, "v1", "rv1");

        vm.expectRevert("VaultFactory: vault already exists");
        vaultFactory.createVault(address(usdc), IReyVault.VaultTier.Stable, "v2", "rv2");
    }

    /// @notice 测试 3.3: 同一资产不同层级可以共存
    function test_VaultFactory_DifferentTiers() public {
        address v1 = vaultFactory.createVault(address(usdc), IReyVault.VaultTier.Stable, "Stable", "rvUSDC-S");
        address v2 = vaultFactory.createVault(address(usdc), IReyVault.VaultTier.Growth, "Growth", "rvUSDC-G");
        address v3 = vaultFactory.createVault(address(usdc), IReyVault.VaultTier.Aggressive, "Aggressive", "rvUSDC-A");

        assertTrue(v1 != v2 && v2 != v3 && v1 != v3, "All vaults should have different addresses");
        assertEq(vaultFactory.vaultCount(), 3, "Should have 3 vaults");

        console.log("--- test_VaultFactory_DifferentTiers ---");
        console.log("  Stable    :", v1);
        console.log("  Growth    :", v2);
        console.log("  Aggressive:", v3);
    }

    // =====================================================================
    //
    //   ⚡ 测试组 4: LeverageTiers (杠杆等级)
    //
    //   ⭐ 等级体系:
    //     ┌──────────┬─────────────┬──────────┬──────────┬─────────────┐
    //     │ 等级     │ 最低 veREY  │ 最大杠杆 │ 宽限期   │ 罚金减免    │
    //     ├──────────┼─────────────┼──────────┼──────────┼─────────────┤
    //     │ Bronze   │ 0           │ 2x       │ 0h       │ 0%          │
    //     │ Silver   │ 1,000       │ 5x       │ 1h       │ 5%          │
    //     │ Gold     │ 10,000      │ 10x      │ 3h       │ 10%         │
    //     │ Diamond  │ 100,000     │ 20x      │ 6h       │ 20%         │
    //     └──────────┴─────────────┴──────────┴──────────┴─────────────┘
    //
    // =====================================================================

    /// @notice 测试 4.1: 杠杆等级查询 — 不同 veREY 对应不同等级
    function test_LeverageTiers_TierMapping() public {
        // Alice 锁定 50,000 REY 2年 → 约 25,000 veREY → Gold 等级
        vm.startPrank(alice);
        reyToken.approve(address(veREY), 50_000e18);
        veREY.createLock(50_000e18, 2 * 365 days);
        vm.stopPrank();

        // 查询 Alice 的等级
        LeverageTiers.Tier aliceTier = leverageTiers.getUserTier(alice);
        uint256 maxLev = leverageTiers.getMaxLeverage(alice);
        uint256 gracePeriod = leverageTiers.getGracePeriod(alice);
        uint256 discount = leverageTiers.getPenaltyDiscount(alice);

        console.log("--- test_LeverageTiers_TierMapping ---");
        console.log("  Alice veREY        :", veREY.balanceOf(alice) / 1e18);
        console.log("  Tier               :", uint256(aliceTier), "(0=Bronze, 1=Silver, 2=Gold, 3=Diamond)");
        console.log("  Max leverage       :", maxLev / 1e18, "x");
        console.log("  Grace period       :", gracePeriod / 3600, "hours");
        console.log("  Penalty discount   :", discount, "bps");

        // Bob 没有 veREY → Bronze
        LeverageTiers.Tier bobTier = leverageTiers.getUserTier(bob);
        assertEq(uint256(bobTier), 0, "Bob should be Bronze (0 veREY)");
        assertEq(leverageTiers.getMaxLeverage(bob), 2e18, "Bronze -> 2x");
    }

    /// @notice 测试 4.2: 杠杆权限检查
    function test_LeverageTiers_LeverageAllowed() public {
        // Bob (Bronze) 想用 3x 杠杆
        assertFalse(
            leverageTiers.isLeverageAllowed(bob, 3e18),
            "Bronze user should not use 3x"
        );

        // Bob (Bronze) 用 2x 杠杆
        assertTrue(
            leverageTiers.isLeverageAllowed(bob, 2e18),
            "Bronze user should use 2x"
        );

        console.log("--- test_LeverageTiers_LeverageAllowed ---");
        console.log("  Bob (Bronze) 3x: REJECTED");
        console.log("  Bob (Bronze) 2x: ALLOWED");
    }

    /// @notice 测试 4.3: Diamond 等级专属权限 — 优先清算权
    function test_LeverageTiers_DiamondPrivilege() public {
        // Alice 锁定足够 REY 达到 Diamond (需 100,000 veREY)
        vm.startPrank(alice);
        reyToken.approve(address(veREY), 200_000e18);
        veREY.createLock(200_000e18, 4 * 365 days); // 4年 → 1:1 → 200,000 veREY
        vm.stopPrank();

        bool hasPriority = leverageTiers.hasPriorityLiquidation(alice);
        assertTrue(hasPriority, "Diamond should have priority liquidation");

        bool bobPriority = leverageTiers.hasPriorityLiquidation(bob);
        assertFalse(bobPriority, "Bronze should NOT have priority liquidation");

        console.log("--- test_LeverageTiers_DiamondPrivilege ---");
        console.log("  Alice (Diamond) priority:", hasPriority);
        console.log("  Bob (Bronze) priority   :", bobPriority);
    }

    // =====================================================================
    //
    //   📋 测试组 5: PositionManager (头寸管理器)
    //
    //   核心概念:
    //     管理所有杠杆头寸的生命周期
    //     仅 LeverageEngine 可以创建/关闭头寸
    //     支持: 创建、追加保证金、关闭、清算
    //
    // =====================================================================

    /// @notice 测试 5.1: 权限控制 — 非 Engine 不能创建头寸
    function test_PositionManager_OnlyEngineCanCreate() public {
        vm.expectRevert("PositionManager: only engine");
        positionManager.createPosition(
            alice,
            IReyLeverage.PositionType.LeveragedLending,
            address(weth),
            address(usdc),
            10e18,
            30e18,
            3e18
        );

        console.log("--- test_PositionManager_OnlyEngineCanCreate ---");
        console.log("  Non-engine create position: REJECTED");
    }

    /// @notice 测试 5.2: Engine 设置后可以创建头寸
    function test_PositionManager_CreatePosition() public {
        // 设置自己为 Engine (测试用)
        positionManager.setLeverageEngine(address(this));

        uint256 posId = positionManager.createPosition(
            alice,
            IReyLeverage.PositionType.LeveragedLending,
            address(weth),
            address(usdc),
            10e18,     // principal
            30e18,     // leveragedAmount
            3e18       // leverage (3x)
        );

        assertEq(posId, 1, "First position should be ID 1");
        assertEq(positionManager.nextPositionId(), 2, "Next ID should be 2");

        // 验证用户头寸列表
        uint256[] memory userPos = positionManager.getUserPositions(alice);
        assertEq(userPos.length, 1, "Alice should have 1 position");
        assertEq(userPos[0], 1, "Position ID should be 1");

        console.log("--- test_PositionManager_CreatePosition ---");
        console.log("  Position ID:", posId);
        console.log("  Principal: 10 ETH, Leverage: 3x");
    }
}

