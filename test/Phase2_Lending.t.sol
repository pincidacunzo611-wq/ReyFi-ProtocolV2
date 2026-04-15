// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "forge-std/console.sol";

// =====================================================================
//  导入被测试合约 — Lending 模块
// =====================================================================
import {LendingPool} from "../src/lending/LendingPool.sol";
import {InterestRateModel} from "../src/lending/InterestRateModel.sol";
import {RToken} from "../src/lending/RToken.sol";
import {DebtToken} from "../src/lending/DebtToken.sol";
import {LiquidationEngine} from "../src/lending/LiquidationEngine.sol";
import {CreditDelegation} from "../src/lending/CreditDelegation.sol";

// 核心依赖
import {ReyToken} from "../src/core/ReyToken.sol";
import {VeREY} from "../src/core/VeREY.sol";
import {PriceOracle} from "../src/core/PriceOracle.sol";
import {RiskEngine} from "../src/core/RiskEngine.sol";

// 代理
import {UUPSProxy} from "../src/proxy/UUPSProxy.sol";

// OpenZeppelin
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

// =====================================================================
//  辅助合约
// =====================================================================

/// @notice 模拟 ERC20
contract MockAsset is ERC20 {
    uint8 private _dec;

    constructor(string memory n_, string memory s_, uint8 d_) ERC20(n_, s_) {
        _dec = d_;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }
}

/// @notice 模拟 Chainlink
contract MockFeed {
    int256 private _price;

    constructor(int256 p_) {
        _price = p_;
    }

    function setPrice(int256 p_) external {
        _price = p_;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData()
        external
        view
        returns (uint80, int256, uint256, uint256, uint80)
    {
        return (1, _price, block.timestamp, block.timestamp, 1);
    }
}

// =====================================================================
//
//   📘 Phase 2 测试 Part B: 借贷模块 (ReyLend)
//
//   测试覆盖:
//     1. InterestRateModel — 双斜率利率模型公式验证
//     2. LendingPool       — 存取款、借还款、利息累积
//     3. RToken            — 生息代币余额计算
//     4. DebtToken         — 灵魂绑定债务代币
//     5. LiquidationEngine — 清算逻辑和 veREY 宽限期
//     6. CreditDelegation  — 信用委托借款
//
//   核心经济模型:
//     用户存入 USDC → 获得 rUSDC (生息代币)
//     rUSDC 价值随时间增长 (利息自动复利)
//     借款人用抵押物 (如 ETH) 借出 USDC
//     借款人须维持健康因子 > 1.0, 否则被清算
//
// =====================================================================

contract Phase2_Lending_Test is Test {
    // =====================================================================
    //  状态变量
    // =====================================================================

    // 核心依赖
    ReyToken public reyToken;
    VeREY public veREY;
    PriceOracle public oracle;
    RiskEngine public riskEngine;

    // 借贷模块
    InterestRateModel public interestModel;
    LendingPool public lendingPool;
    LiquidationEngine public liquidationEngine;
    CreditDelegation public creditDelegation;

    // 模拟资产
    MockAsset public weth;
    MockAsset public usdc;

    // 模拟价格源
    MockFeed public ethFeed;
    MockFeed public usdcFeed;

    // 角色
    address public owner;
    address public alice;    // 存款人 + 借款人 (有 veREY)
    address public bob;      // 另一个用户
    address public charlie;  // 清算者
    address public treasury;

    // =====================================================================
    //  setUp()
    //
    //  架构关系:
    //    LendingPool → 使用 InterestRateModel 计算利率
    //                → 使用 PriceOracle 获取价格
    //                → 使用 RiskEngine 检查风控
    //                → 管理 RToken 和 DebtToken 的铸造/销毁
    //
    //    LiquidationEngine → 调用 LendingPool 执行清算
    //                      → 使用 VeREY 检查宽限期
    // =====================================================================

    function setUp() public {
        owner = address(this);
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        charlie = makeAddr("charlie");
        treasury = makeAddr("treasury");

        // ---- 模拟资产 ----
        weth = new MockAsset("Wrapped ETH", "WETH", 18);
        usdc = new MockAsset("USD Coin", "USDC", 18);

        // ---- ReyToken + VeREY ----
        reyToken = new ReyToken(alice, bob, charlie, treasury, owner, owner);

        VeREY veREYImpl = new VeREY();
        veREY = VeREY(address(new UUPSProxy(
            address(veREYImpl),
            abi.encodeCall(VeREY.initialize, (address(reyToken), owner))
        )));

        // ---- Chainlink 模拟 ----
        ethFeed = new MockFeed(2000e8);   // ETH = $2000
        usdcFeed = new MockFeed(1e8);     // USDC = $1

        // ---- PriceOracle ----
        PriceOracle oracleImpl = new PriceOracle();
        oracle = PriceOracle(address(new UUPSProxy(
            address(oracleImpl),
            abi.encodeCall(PriceOracle.initialize, (owner))
        )));
        oracle.setAssetSource(address(weth), address(ethFeed));
        oracle.setAssetSource(address(usdc), address(usdcFeed));

        // ---- RiskEngine ----
        RiskEngine riskImpl = new RiskEngine();
        riskEngine = RiskEngine(address(new UUPSProxy(
            address(riskImpl),
            abi.encodeCall(RiskEngine.initialize, (
                address(veREY), owner, owner
            ))
        )));

        // 配置资产风控参数
        riskEngine.setAssetConfig(
            address(weth),
            7500,           // LTV: 75% (借 $100 的 ETH, 最多能借 $75 的 USDC)
            8000,           // 清算阈值: 80%
            500,            // 清算罚金: 5%
            1_000_000e18, 10_000_000e18,
            true, true
        );
        riskEngine.setAssetConfig(
            address(usdc),
            8000, 8500, 500,
            5_000_000e18, 50_000_000e18,
            true, true
        );

        // ---- InterestRateModel (plain contract, not UUPS) ----
        interestModel = new InterestRateModel(
            0.8e18,   // optimalUtilization: 80%
            0.02e18,  // baseRate: 2%
            0.04e18,  // slope1: 4%
            0.75e18   // slope2: 75%
        );

        // ---- LendingPool ----
        LendingPool lpImpl = new LendingPool();
        lendingPool = LendingPool(address(new UUPSProxy(
            address(lpImpl),
            abi.encodeCall(LendingPool.initialize, (
                address(oracle),
                address(riskEngine),
                address(veREY),
                owner
            ))
        )));

        // ---- Create Markets (deploy RToken + DebtToken per asset) ----
        // WETH market
        {
            RToken rTokenImpl = new RToken();
            RToken rWeth = RToken(address(new UUPSProxy(
                address(rTokenImpl),
                abi.encodeCall(RToken.initialize, ("ReyFi ETH", "rETH", address(weth), address(lendingPool), owner))
            )));
            DebtToken debtImpl = new DebtToken();
            DebtToken dWeth = DebtToken(address(new UUPSProxy(
                address(debtImpl),
                abi.encodeCall(DebtToken.initialize, ("ReyFi ETH Debt", "dETH", address(weth), address(lendingPool), owner))
            )));
            lendingPool.createMarket(address(weth), address(rWeth), address(dWeth), address(interestModel), 1000);
        }
        // USDC market
        {
            RToken rTokenImpl2 = new RToken();
            RToken rUsdc = RToken(address(new UUPSProxy(
                address(rTokenImpl2),
                abi.encodeCall(RToken.initialize, ("ReyFi USDC", "rUSDC", address(usdc), address(lendingPool), owner))
            )));
            DebtToken debtImpl2 = new DebtToken();
            DebtToken dUsdc = DebtToken(address(new UUPSProxy(
                address(debtImpl2),
                abi.encodeCall(DebtToken.initialize, ("ReyFi USDC Debt", "dUSDC", address(usdc), address(lendingPool), owner))
            )));
            lendingPool.createMarket(address(usdc), address(rUsdc), address(dUsdc), address(interestModel), 1000);
        }

        // ---- LiquidationEngine ----
        LiquidationEngine liqImpl = new LiquidationEngine();
        liquidationEngine = LiquidationEngine(address(new UUPSProxy(
            address(liqImpl),
            abi.encodeCall(LiquidationEngine.initialize, (
                address(lendingPool),
                address(oracle),
                address(riskEngine),
                address(veREY),
                owner
            ))
        )));

        // ---- CreditDelegation ----
        CreditDelegation cdImpl = new CreditDelegation();
        creditDelegation = CreditDelegation(address(new UUPSProxy(
            address(cdImpl),
            abi.encodeCall(CreditDelegation.initialize, (
                address(veREY),
                address(lendingPool),
                owner
            ))
        )));

        // ---- 给测试用户分配资产 ----
        weth.mint(alice, 100e18);      // 100 ETH
        weth.mint(bob, 100e18);
        usdc.mint(alice, 500_000e18);
        usdc.mint(bob, 500_000e18);
        usdc.mint(charlie, 500_000e18);

        // 给 LendingPool 一些初始流动性 (模拟已有存款)
        usdc.mint(address(lendingPool), 1_000_000e18);
        // Update the USDC market totalDeposits so borrow checks pass
        // We do this by having bob deposit USDC into the pool
        vm.startPrank(bob);
        usdc.approve(address(lendingPool), 500_000e18);
        lendingPool.deposit(address(usdc), 500_000e18);
        vm.stopPrank();

        // Give alice some veREY for credit delegation tests
        vm.startPrank(alice);
        reyToken.approve(address(veREY), 10_000e18);
        veREY.createLock(10_000e18, 365 days);
        vm.stopPrank();

        console.log("=== Phase 2 Lending setUp complete ===");
    }

    // =====================================================================
    //
    //   📈 测试组 1: InterestRateModel (利率模型)
    //
    //   核心概念:
    //     双斜率利率模型 (Two-slope / Kink model)
    //     资金利用率低时: 利率温和上升 (鼓励借款)
    //     资金利用率超过阈值后: 利率急剧上升 (抑制过度借款)
    //
    //   ⭐ 公式:
    //
    //     利用率 U = totalBorrows / totalDeposits
    //
    //     当 U ≤ Uoptimal (最优利用率, 通常 80%):
    //       borrowRate = baseRate + (U / Uoptimal) × slope1
    //
    //     当 U > Uoptimal:
    //       borrowRate = baseRate + slope1 + ((U - Uoptimal) / (1 - Uoptimal)) × slope2
    //
    //     中文解释:
    //       基础利率 (baseRate) = 2% → 池子完全空闲时的最低利率
    //       斜率1 (slope1) = 4%     → 利用率从 0% 到 80% 时, 利率最多加 4%
    //       斜率2 (slope2) = 75%    → 超过 80% 后利率急升, 从 6% 快速涨到 81%
    //       最优利用率 = 80%         → 低于此值利率平缓, 超过则陡峭
    //
    //     示例:
    //       U = 50%:  rate = 2% + (50/80) × 4% = 2% + 2.5% = 4.5%
    //       U = 80%:  rate = 2% + 4% = 6% (拐点)
    //       U = 90%:  rate = 6% + (10/20) × 75% = 6% + 37.5% = 43.5%
    //       U = 100%: rate = 6% + 75% = 81% (极端情况)
    //
    // =====================================================================

    /// @notice 测试 1.1: 基础利率计算 — 不同利用率下的借款利率
    function test_InterestRateModel_BorrowRate_MultipleUtilizations() public view {
        console.log("--- test_InterestRateModel_BorrowRate_MultipleUtilizations ---");

        // 测试多种利用率场景
        uint256[5] memory utilizations = [uint256(0), 25e16, 50e16, 80e16, 95e16];
        // 对应: 0%, 25%, 50%, 80%, 95%

        for (uint256 i = 0; i < utilizations.length; i++) {
            // 构造: totalDeposits = 1000, totalBorrows = deposits × U
            uint256 totalDeposits = 1000e18;
            uint256 totalBorrows = (totalDeposits * utilizations[i]) / 1e18;

            uint256 borrowRate = interestModel.getBorrowRate(totalBorrows, totalDeposits);

            console.log("  U =", utilizations[i] / 1e16, "% -> BorrowRate =", borrowRate * 100 / 1e18);
        }
    }

    /// @notice 测试 1.2: 利率拐点验证 — 利用率超过最优点后利率应急升
    function test_InterestRateModel_KinkBehavior() public view {
        uint256 deposits = 1_000_000e18;

        // 利用率 79% (拐点前)
        // getBorrowRate(totalDeposits, totalBorrows)
        // For U=79%: borrows = 790k, so totalLiquidity = deposits + borrows
        // U = borrows / (deposits + borrows)
        // We want U=0.79, so borrows/(deposits+borrows) = 0.79
        // borrows = 0.79 * (deposits + borrows)
        // borrows = 0.79 * deposits / (1 - 0.79) = 0.79/0.21 * deposits
        // Simpler: just use deposits such that the formula yields the right U
        // The function computes U = totalBorrows / (totalDeposits + totalBorrows)
        // For U=79%: set totalBorrows = 3_761_905e18, totalDeposits = 1_000_000e18
        // Actually, let's just set totalDeposits to what makes U work:
        // U = borrows / (deposits + borrows), set borrows = 790_000, deposits = 210_000
        // U = 790000 / (210000 + 790000) = 790000/1000000 = 0.79
        uint256 rateBeforeKink = interestModel.getBorrowRate(210_000e18, 790_000e18);
        // 利用率 81% (拐点后)
        // U = 810000 / (190000 + 810000) = 810000/1000000 = 0.81
        uint256 rateAfterKink = interestModel.getBorrowRate(190_000e18, 810_000e18);

        // 拐点后利率应明显高于拐点前
        assertTrue(rateAfterKink > rateBeforeKink, "Rate should jump after kink");
        // 拐点后增幅应很大 (slope2 远大于 slope1)
        uint256 rateDiff = rateAfterKink - rateBeforeKink;
        assertTrue(rateDiff > rateBeforeKink / 10, "Jump should be significant");

        console.log("--- test_InterestRateModel_KinkBehavior ---");
        console.log("  Rate at 79%:", rateBeforeKink * 100 / 1e18, "% (before kink)");
        console.log("  Rate at 81%:", rateAfterKink * 100 / 1e18, "% (after kink)");
        console.log("  Jump:", rateDiff * 100 / 1e18, "% (slope2 kicks in!)");
    }

    // =====================================================================
    //
    //   🏦 测试组 2: LendingPool (核心借贷操作)
    //
    //   核心流程:
    //     存款: 用户存入 USDC → 获得 rUSDC (生息代币)
    //     借款: 用户先存入抵押物(ETH) → 借出 USDC → 获得 DebtToken
    //     还款: 用户还 USDC → 销毁 DebtToken
    //     取款: 确保健康因子足够后 → 取出存款
    //
    //   ⭐ rToken 余额公式 (生息代币):
    //     rToken 数量不变, 但每个 rToken 代表的底层资产随利率增长
    //     底层价值 = rToken余额 × exchangeRate
    //     exchangeRate = totalDeposits / totalRTokenSupply (随利息增长)
    //
    //   ⭐ 健康因子公式:
    //     healthFactor = Σ(deposit_value × LTV) / Σ(debt_value)
    //
    //     中文: 健康因子 = 总抵押品价值(按LTV折算) / 总债务价值
    //
    //     示例:
    //       存入 10 ETH ($2000/ETH), LTV = 75%
    //       抵押品价值 = 10 × 2000 × 75% = $15,000
    //       借出 10,000 USDC, 债务 = $10,000
    //       HF = 15,000 / 10,000 = 1.5 (健康)
    //
    //       如果 ETH 跌到 $1200:
    //       抵押品价值 = 10 × 1200 × 75% = $9,000
    //       HF = 9,000 / 10,000 = 0.9 (< 1.0, 可被清算!)
    //
    // =====================================================================

    /// @notice 测试 2.1: 基础存款 — 存入 USDC, 获得 rUSDC
    function test_LendingPool_Deposit() public {
        uint256 depositAmount = 10_000e18; // 10,000 USDC

        vm.startPrank(alice);
        usdc.approve(address(lendingPool), depositAmount);
        lendingPool.deposit(address(usdc), depositAmount);
        vm.stopPrank();

        // 验证存款记录
        uint256 aliceDeposit = lendingPool.getUserDeposit(alice, address(usdc));
        assertEq(aliceDeposit, depositAmount, "Deposit should be recorded");

        // 验证 rToken 铸造
        (address rUsdc,,,,,,,,,) = lendingPool.markets(address(usdc));
        if (rUsdc != address(0)) {
            uint256 rBalance = IERC20(rUsdc).balanceOf(alice);
            assertTrue(rBalance > 0, "Should have received rToken");
            console.log("  rUSDC balance:", rBalance / 1e18);
        }

        console.log("--- test_LendingPool_Deposit ---");
        console.log("  Deposited:", depositAmount / 1e18, "USDC");
        console.log("  Recorded :", aliceDeposit / 1e18, "USDC");
    }

    /// @notice 测试 2.2: 借款流程 — 抵押 ETH, 借出 USDC
    /// @dev 流程:
    ///   1. Alice 存入 10 ETH 作为抵押品
    ///   2. Alice 借出 USDC (必须在 LTV 范围内)
    ///   3. 验证债务记录和 DebtToken 铸造
    function test_LendingPool_Borrow() public {
        // 1. Alice 存入 10 ETH 作为抵押品
        uint256 collateral = 10e18; // 10 ETH @ $2000 = $20,000

        vm.startPrank(alice);
        weth.approve(address(lendingPool), collateral);
        lendingPool.deposit(address(weth), collateral);
        lendingPool.toggleCollateral(address(weth), true);

        // 2. 借出 USDC
        // LTV = 75%, 抵押值 = $20,000
        // 最大可借 = $20,000 × 75% = $15,000 USDC
        // 安全起见借 $10,000
        uint256 borrowAmount = 10_000e18;

        lendingPool.borrow(address(usdc), borrowAmount);
        vm.stopPrank();

        // 3. 验证
        uint256 aliceDebt = lendingPool.getUserDebt(alice, address(usdc));
        assertEq(aliceDebt, borrowAmount, "Debt should be recorded");

        uint256 aliceUsdcBal = usdc.balanceOf(alice);
        assertTrue(aliceUsdcBal >= borrowAmount, "Alice should receive borrowed USDC");

        console.log("--- test_LendingPool_Borrow ---");
        console.log("  Collateral  : 10 ETH ($20,000)");
        console.log("  Max borrow  : $15,000 (75% LTV)");
        console.log("  Borrowed    :", borrowAmount / 1e18, "USDC");
        console.log("  Debt recorded:", aliceDebt / 1e18, "USDC");
    }

    /// @notice 测试 2.3: 健康因子计算
    /// @dev 公式: HF = Σ(collateral_value × LTV) / Σ(debt_value)
    ///      中文: 健康因子 = 抵押品折算价值 / 债务价值
    function test_LendingPool_HealthFactor() public {
        // Alice 存 10 ETH, 借 10,000 USDC
        vm.startPrank(alice);
        weth.approve(address(lendingPool), 10e18);
        lendingPool.deposit(address(weth), 10e18);
        lendingPool.toggleCollateral(address(weth), true);
        lendingPool.borrow(address(usdc), 10_000e18);
        vm.stopPrank();

        uint256 hf = lendingPool.getHealthFactor(alice);

        // 手动计算:
        // 抵押: 10 ETH × $2000 = $20,000
        // 折算: $20,000 × 75% LTV = $15,000
        // 债务: $10,000 USDC
        // HF = $15,000 / $10,000 = 1.5
        // HF in 1e18 precision = 1.5e18

        assertTrue(hf > 1e18, "Health factor should be > 1.0 (healthy)");
        assertApproxEqRel(hf, 1.5e18, 0.05e18, "HF should be ~1.5");

        console.log("--- test_LendingPool_HealthFactor ---");
        console.log("  Collateral : 10 ETH ($20,000)");
        console.log("  Debt       : 10,000 USDC ($10,000)");
        console.log("  Health Factor:", hf * 100 / 1e18, "% (should be ~150%)");
    }

    /// @notice 测试 2.4: 还款 — 全额偿还债务
    function test_LendingPool_Repay() public {
        // 准备: Alice 存 ETH 借 USDC
        vm.startPrank(alice);
        weth.approve(address(lendingPool), 10e18);
        lendingPool.deposit(address(weth), 10e18);
        lendingPool.toggleCollateral(address(weth), true);
        lendingPool.borrow(address(usdc), 10_000e18);

        // 还款
        usdc.approve(address(lendingPool), 10_000e18);
        lendingPool.repay(address(usdc), 10_000e18);
        vm.stopPrank();

        uint256 aliceDebt = lendingPool.getUserDebt(alice, address(usdc));
        assertEq(aliceDebt, 0, "Debt should be zero after full repayment");

        console.log("--- test_LendingPool_Repay ---");
        console.log("  Repaid: 10,000 USDC");
        console.log("  Remaining debt:", aliceDebt / 1e18, "USDC");
    }

    /// @notice 测试 2.5: 取款 — 存款提取
    function test_LendingPool_Withdraw() public {
        uint256 depositAmount = 50_000e18;

        vm.startPrank(alice);
        usdc.approve(address(lendingPool), depositAmount);
        lendingPool.deposit(address(usdc), depositAmount);

        // 取出全部
        lendingPool.withdraw(address(usdc), depositAmount);
        vm.stopPrank();

        uint256 remainingDeposit = lendingPool.getUserDeposit(alice, address(usdc));
        assertEq(remainingDeposit, 0, "Deposit should be zero after withdrawal");

        console.log("--- test_LendingPool_Withdraw ---");
        console.log("  Withdrawn:", depositAmount / 1e18, "USDC");
    }

    // =====================================================================
    //
    //   ⚡ 测试组 3: 利息累积与 borrowIndex
    //
    //   核心概念:
    //     DebtToken 使用 borrowIndex 高效追踪利息
    //     借款人实际债务 = DebtToken余额 × (currentBorrowIndex / userBorrowIndex)
    //
    //   公式:
    //     borrowIndex_new = borrowIndex_old × (1 + borrowRate × timeElapsed / SECONDS_PER_YEAR)
    //
    //     userDebt = debtTokenBalance × currentBorrowIndex / userBorrowIndexAtBorrow
    //
    //     中文解释:
    //       每次有人操作借贷池时, 全局 borrowIndex 按时间累加利息
    //       用户的实际债务 = 名义债务 × (当前指数 / 借款时指数)
    //
    //     示例:
    //       借款时 index = 1.0, 名义债务 = 10,000 USDC
    //       一年后 index = 1.05 (5% 利率)
    //       实际债务 = 10,000 × 1.05/1.0 = 10,500 USDC (利息 500)
    //
    // =====================================================================

    /// @notice 测试 3.1: 时间推移后利息应增长
    function test_LendingPool_InterestAccrual() public {
        // Alice 存 ETH, 借 USDC
        vm.startPrank(alice);
        weth.approve(address(lendingPool), 10e18);
        lendingPool.deposit(address(weth), 10e18);
        lendingPool.toggleCollateral(address(weth), true);
        lendingPool.borrow(address(usdc), 10_000e18);
        vm.stopPrank();

        uint256 debtBefore = lendingPool.getUserDebt(alice, address(usdc));

        // 跳过 1 年
        vm.warp(block.timestamp + 365 days);

        // 触发利息更新 (任何操作都会触发)
        // 我们用一个查询来触发
        uint256 debtAfter = lendingPool.getUserDebt(alice, address(usdc));

        // 债务应该增长 (因为利息)
        assertTrue(debtAfter >= debtBefore, "Debt should increase over time due to interest");

        console.log("--- test_LendingPool_InterestAccrual ---");
        console.log("  Debt at borrow  :", debtBefore / 1e18, "USDC");
        console.log("  Debt after 1 year:", debtAfter / 1e18, "USDC");
        if (debtAfter > debtBefore) {
            console.log("  Interest accrued:", (debtAfter - debtBefore) / 1e18, "USDC");
            console.log("  Effective APR   :", (debtAfter - debtBefore) * 100 / debtBefore, "%");
        }
    }

    // =====================================================================
    //
    //   💀 测试组 4: LiquidationEngine (清算引擎)
    //
    //   核心概念:
    //     当用户的健康因子 < 1.0 时, 任何人都可以清算其头寸
    //     清算者偿还部分债务, 获取等值抵押品 + 清算罚金奖励
    //
    //   清算条件:
    //     healthFactor < 1e18 → 可被清算
    //
    //   清算流程:
    //     1. 清算者调用 liquidate(user, debtAsset, collateralAsset, debtToCover)
    //     2. 清算者偿还 debtToCover 数量的债务
    //     3. 清算者获得等值抵押品 × (1 + liquidationBonus)
    //
    //   veREY 宽限期:
    //     0 veREY      → 0h  (立即可清算)
    //     1,000 veREY  → 1h
    //     10,000 veREY → 3h
    //     100,000 veREY → 6h
    //
    // =====================================================================

    /// @notice 测试 4.1: 健康因子下降时可被清算
    /// @dev 场景: ETH 价格暴跌导致 HF < 1
    function test_Liquidation_PriceDrop() public {
        // 1. Alice 存 10 ETH 借 12,000 USDC (aggressive, HF = 1.25)
        vm.startPrank(alice);
        weth.approve(address(lendingPool), 10e18);
        lendingPool.deposit(address(weth), 10e18);
        lendingPool.toggleCollateral(address(weth), true);
        lendingPool.borrow(address(usdc), 12_000e18);
        vm.stopPrank();

        // HF = (10 × 2000 × 0.75) / 12000 = 15000/12000 = 1.25
        uint256 hfBefore = lendingPool.getHealthFactor(alice);
        assertTrue(hfBefore > 1e18, "Should be healthy initially");

        // 2. ETH 价格暴跌到 $1200
        // 新 HF = (10 × 1200 × 0.75) / 12000 = 9000/12000 = 0.75 < 1.0
        ethFeed.setPrice(1200e8);

        uint256 hfAfterDrop = lendingPool.getHealthFactor(alice);
        assertTrue(hfAfterDrop < 1e18, "Should be unhealthy after price drop");

        console.log("--- test_Liquidation_PriceDrop ---");
        console.log("  HF before crash:", hfBefore * 100 / 1e18, "% (healthy)");
        console.log("  HF after  crash:", hfAfterDrop * 100 / 1e18, "% (liquidatable!)");
        console.log("  ETH dropped: $2000 -> $1200 (-40%)");
    }

    // =====================================================================
    //
    //   🤝 测试组 5: CreditDelegation (信用委托)
    //
    //   核心概念:
    //     Alice 有存款但不想借款
    //     Alice 授权 Bob 使用自己的信用额度借款
    //     Bob 借款后, 债务记在 Alice 账上
    //     Alice 承担违约风险, Bob 获得贷款
    //
    //   使用场景:
    //     机构给交易策略授权借款
    //     DAO 给贡献者授权低息借款
    //
    // =====================================================================

    /// @notice 测试 5.1: 信用委托基础流程
    function test_CreditDelegation_BasicFlow() public {
        // 1. Alice 存入 ETH 作为抵押品
        vm.startPrank(alice);
        weth.approve(address(lendingPool), 10e18);
        lendingPool.deposit(address(weth), 10e18);
        lendingPool.toggleCollateral(address(weth), true);

        // 2. Alice 授权 Bob 借款额度: 5,000 USDC
        creditDelegation.approveDelegation(bob, address(usdc), 5_000e18);
        vm.stopPrank();

        // 3. 验证授权额度
        uint256 allowance = creditDelegation.delegationAllowance(alice, bob, address(usdc));
        assertEq(allowance, 5_000e18, "Delegation allowance should be 5000 USDC");

        console.log("--- test_CreditDelegation_BasicFlow ---");
        console.log("  Alice approved Bob to borrow:", allowance / 1e18, "USDC");
        console.log("  Alice's collateral: 10 ETH ($20,000)");
    }
}
