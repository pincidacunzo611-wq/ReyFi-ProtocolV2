// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "forge-std/console.sol";

// =====================================================================
//  导入被测试合约 — 外围层 (Periphery) 完整套件
// =====================================================================
import {ReyMulticall} from "../src/periphery/ReyMulticall.sol";
import {ReyZap} from "../src/periphery/ReyZap.sol";
import {ReyPositionHelper} from "../src/periphery/ReyPositionHelper.sol";
import {ReyAccountManager} from "../src/periphery/ReyAccountManager.sol";

// DEX 核心
import {ReyFactory} from "../src/dex/ReyFactory.sol";
import {ReyPair} from "../src/dex/ReyPair.sol";

// 借贷核心
import {LendingPool} from "../src/lending/LendingPool.sol";
import {RToken} from "../src/lending/RToken.sol";
import {DebtToken} from "../src/lending/DebtToken.sol";
import {InterestRateModel} from "../src/lending/InterestRateModel.sol";

// 金库
import {BaseVault} from "../src/vault/BaseVault.sol";

// 核心代币
import {ReyToken} from "../src/core/ReyToken.sol";
import {VeREY} from "../src/core/VeREY.sol";

// 接口
import {IReyOptions} from "../src/interfaces/IReyOptions.sol";
import {IReyFutures} from "../src/interfaces/IReyFutures.sol";
import {IReyBonds} from "../src/interfaces/IReyBonds.sol";
import {IVeREY} from "../src/interfaces/IVeREY.sol";
import {IReyVault} from "../src/interfaces/IReyVault.sol";
import {IRiskEngine} from "../src/interfaces/IRiskEngine.sol";
import {IPriceOracle} from "../src/interfaces/IPriceOracle.sol";

// 代理
import {UUPSProxy} from "../src/proxy/UUPSProxy.sol";

// =====================================================================
//
//   📘 Phase 6b 测试: 外围层完整套件
//
//   测试覆盖:
//     Part A — ReyMulticall (批量原子调用):
//       1. multicall — 多步批量成功
//       2. multicall — 单步失败全部回滚
//       3. tryMulticall — 部分失败不回滚
//       4. multicallWithDeadline — 过期回滚
//
//     Part B — ReyZap (一键组合器):
//       5. easyDeposit — 一键存入 ReyLend
//       6. easyLP — 单币 → LP
//       7. easyExit — LP → 单币退出
//
//     Part C — ReyPositionHelper (头寸管理):
//       8. getPortfolioOverview — 全局资产查询
//       9. migratePosition — 金库间迁移
//      10. getEffectiveLeverage — 有效杠杆
//
//     Part D — ReyAccountManager (账户管理):
//      11. approveAll / revokeAll — 批量授权/撤销
//      12. createSubAccount — 子账户创建
//      13. setSubAccountLimits — 子账户限额
//
// =====================================================================

// =====================================================================
//  Mock 合约
// =====================================================================

/// @dev 简易 ERC20 Mock
contract MockERC20 {
    string public name;
    string public symbol;
    uint8 public decimals;
    uint256 public totalSupply;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory _name, string memory _symbol, uint8 _decimals) {
        name = _name;
        symbol = _symbol;
        decimals = _decimals;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "ERC20: insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "ERC20: insufficient");
        if (msg.sender != from) {
            require(allowance[from][msg.sender] >= amount, "ERC20: allowance");
            allowance[from][msg.sender] -= amount;
        }
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev 简易 WETH Mock
contract MockWETH {
    string public name = "Wrapped Ether";
    string public symbol = "WETH";
    uint8 public decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function deposit() external payable { balanceOf[msg.sender] += msg.value; }
    function withdraw(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        payable(msg.sender).transfer(amount);
    }
    function totalSupply() external view returns (uint256) { return address(this).balance; }
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount; return true;
    }
    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount; balanceOf[to] += amount; return true;
    }
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (msg.sender != from) { allowance[from][msg.sender] -= amount; }
        balanceOf[from] -= amount; balanceOf[to] += amount; return true;
    }
    receive() external payable { balanceOf[msg.sender] += msg.value; }
}

/// @dev Mock 价格预言机
contract MockPriceOracle is IPriceOracle {
    mapping(address => uint256) public prices;
    function setPrice(address asset, uint256 price) external { prices[asset] = price; }
    function getPrice(address asset) external view override returns (uint256) { return prices[asset]; }
    function getPriceWithValidity(address asset) external view override returns (uint256 price, bool isValid) {
        return (prices[asset], prices[asset] > 0);
    }
    function setAssetSource(address, address) external override {}
}

/// @dev Mock 风险引擎
contract MockRiskEngine is IRiskEngine {
    mapping(address => AssetConfig) public _configs;
    function setConfig(address asset, uint256 ltv, uint256 lt, uint256 lp, bool borrowable) external {
        _configs[asset] = AssetConfig(ltv, lt, lp, 0, 0, true, borrowable, true);
    }
    function getAssetConfig(address asset) external view override returns (AssetConfig memory) { return _configs[asset]; }
    function isModulePaused(address) external pure override returns (bool) { return false; }
    function isGlobalPaused() external pure override returns (bool) { return false; }
    function getLeverageTier(uint256) external pure override returns (uint256) { return 2; }
    function getGracePeriod(uint256) external pure override returns (uint256) { return 0; }
}

/// @dev Mock Options
contract MockOptions is IReyOptions {
    function buyOption(OptionType, address, address, uint256, uint256, uint256)
        external pure override returns (uint256, uint256) { return (1, 0); }
    function writeOption(OptionType, address, address, uint256, uint256, uint256, uint256)
        external pure override returns (uint256) { return 1; }
    function exercise(uint256) external pure override returns (uint256) { return 0; }
    function settle(uint256) external pure override {}
    function getOption(uint256) external pure override returns (Option memory o) { return o; }
    function calculatePremium(OptionType, address, uint256, uint256, uint256)
        external pure override returns (uint256) { return 0; }
    function getUserOptions(address) external pure override returns (uint256[] memory) {
        return new uint256[](0);
    }
    function getPool(address, address) external pure override returns (OptionPool memory p) { return p; }
}

/// @dev Mock Futures
contract MockFutures is IReyFutures {
    function openPosition(address, address, uint256, Side, uint256, uint256)
        external pure override returns (uint256) { return 1; }
    function closePosition(uint256) external pure override returns (int256) { return 0; }
    function addMargin(uint256, uint256) external pure override {}
    function removeMargin(uint256, uint256) external pure override {}
    function settleFundingRate(address) external pure override {}
    function getPosition(uint256) external pure override returns (FuturesPosition memory p) { return p; }
    function getUserPositions(address) external pure override returns (uint256[] memory) {
        return new uint256[](0);
    }
    function getMarket(address) external pure override returns (Market memory m) { return m; }
    function getUnrealisedPnL(uint256) external pure override returns (int256) { return 0; }
    function getMarginRatio(uint256) external pure override returns (uint256) { return 1e18; }
    function isLiquidatable(uint256) external pure override returns (bool) { return false; }
}

/// @dev Mock Bonds
contract MockBonds is IReyBonds {
    function createSeries(address, BondTier, uint256, uint256, uint256)
        external pure override returns (uint256) { return 1; }
    function purchaseBond(uint256, uint256) external pure override returns (uint256) { return 1; }
    function redeemBond(uint256) external pure override returns (uint256) { return 0; }
    function getSeries(uint256) external pure override returns (BondSeries memory s) { return s; }
    function getBondData(uint256) external pure override returns (BondData memory d) { return d; }
    function calculatePayout(uint256) external pure override returns (uint256) { return 0; }
    function isMatured(uint256) external pure override returns (bool) { return false; }
}

/// @dev 用于测试 Multicall 的简单计数器合约
contract SimpleCounter {
    uint256 public count;

    function increment() external returns (uint256) {
        count++;
        return count;
    }

    function incrementBy(uint256 amount) external returns (uint256) {
        count += amount;
        return count;
    }

    function failAlways() external pure {
        revert("SimpleCounter: FORCED_FAILURE");
    }

    function getCount() external view returns (uint256) {
        return count;
    }
}

// =====================================================================
//  测试合约
// =====================================================================
contract Phase6b_Periphery_Test is Test {
    // =====================================================================
    //  状态变量
    // =====================================================================

    // 外围层
    ReyMulticall public multicall;
    ReyZap public zap;
    ReyPositionHelper public positionHelper;
    ReyAccountManager public accountManager;

    // DEX
    ReyFactory public dexFactory;

    // 借贷
    LendingPool public lendingPool;
    RToken public rTokenUSDC;
    DebtToken public debtTokenUSDC;
    RToken public rTokenDAI;
    DebtToken public debtTokenDAI;

    // 代币
    MockERC20 public usdc;
    MockERC20 public dai;
    MockWETH public weth;

    // 核心
    ReyToken public reyToken;
    VeREY public veREY;

    // Mocks
    MockPriceOracle public oracle;
    MockRiskEngine public riskEngine;
    MockOptions public mockOptions;
    MockFutures public mockFutures;
    MockBonds public mockBonds;
    InterestRateModel public irm;

    // 辅助
    SimpleCounter public counter;

    // 用户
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

        // ---- 基础代币 ----
        usdc = new MockERC20("USD Coin", "USDC", 18);
        dai = new MockERC20("Dai", "DAI", 18);
        weth = new MockWETH();

        // ---- 核心代币 ----
        reyToken = new ReyToken(alice, bob, owner, owner, owner, owner);
        VeREY veREYImpl = new VeREY();
        veREY = VeREY(address(new UUPSProxy(
            address(veREYImpl),
            abi.encodeCall(VeREY.initialize, (address(reyToken), owner))
        )));

        // ---- DEX ----
        dexFactory = new ReyFactory(owner);

        // ---- 借贷 ----
        oracle = new MockPriceOracle();
        riskEngine = new MockRiskEngine();
        irm = new InterestRateModel(0.8e18, 0.02e18, 0.04e18, 0.75e18);

        LendingPool lpImpl = new LendingPool();
        lendingPool = LendingPool(address(new UUPSProxy(
            address(lpImpl),
            abi.encodeCall(LendingPool.initialize, (
                address(oracle), address(riskEngine), address(veREY), owner
            ))
        )));

        // rToken & DebtToken for USDC
        RToken rImpl1 = new RToken();
        rTokenUSDC = RToken(address(new UUPSProxy(address(rImpl1),
            abi.encodeCall(RToken.initialize, ("ReyFi USDC", "rUSDC", address(usdc), address(lendingPool), owner))
        )));
        DebtToken dImpl1 = new DebtToken();
        debtTokenUSDC = DebtToken(address(new UUPSProxy(address(dImpl1),
            abi.encodeCall(DebtToken.initialize, ("Debt USDC", "dUSDC", address(usdc), address(lendingPool), owner))
        )));

        // rToken & DebtToken for DAI
        RToken rImpl2 = new RToken();
        rTokenDAI = RToken(address(new UUPSProxy(address(rImpl2),
            abi.encodeCall(RToken.initialize, ("ReyFi DAI", "rDAI", address(dai), address(lendingPool), owner))
        )));
        DebtToken dImpl2 = new DebtToken();
        debtTokenDAI = DebtToken(address(new UUPSProxy(address(dImpl2),
            abi.encodeCall(DebtToken.initialize, ("Debt DAI", "dDAI", address(dai), address(lendingPool), owner))
        )));

        // 创建市场
        lendingPool.createMarket(address(usdc), address(rTokenUSDC), address(debtTokenUSDC), address(irm), 1000);
        lendingPool.createMarket(address(dai), address(rTokenDAI), address(debtTokenDAI), address(irm), 1000);

        // 配置风险 + 价格
        oracle.setPrice(address(usdc), 1e8);
        oracle.setPrice(address(dai), 1e8);
        riskEngine.setConfig(address(usdc), 8000, 8500, 500, true);
        riskEngine.setConfig(address(dai), 7500, 8000, 500, true);

        // ---- Mocks ----
        mockOptions = new MockOptions();
        mockFutures = new MockFutures();
        mockBonds = new MockBonds();

        // ---- 部署外围层 ----

        // 1. ReyMulticall
        multicall = new ReyMulticall();

        // 2. ReyZap
        zap = new ReyZap(
            address(dexFactory), address(weth), address(lendingPool),
            address(mockOptions), address(mockFutures), address(mockBonds),
            address(veREY)
        );

        // 3. ReyPositionHelper
        positionHelper = new ReyPositionHelper(
            address(lendingPool), address(dexFactory), address(oracle),
            address(veREY), address(mockFutures), address(mockOptions)
        );

        // 4. ReyAccountManager (UUPS)
        ReyAccountManager amImpl = new ReyAccountManager();
        accountManager = ReyAccountManager(address(new UUPSProxy(
            address(amImpl),
            abi.encodeCall(ReyAccountManager.initialize, (
                address(lendingPool), address(dexFactory), address(veREY), owner
            ))
        )));

        // 添加核心模块到 AccountManager
        accountManager.addCoreModule(address(lendingPool));
        accountManager.addCoreModule(address(dexFactory));

        // ---- 辅助合约 ----
        counter = new SimpleCounter();

        // ---- 分发代币 ----
        uint256 mintAmount = 1_000_000e18;
        usdc.mint(alice, mintAmount);
        usdc.mint(bob, mintAmount);
        dai.mint(alice, mintAmount);
        dai.mint(bob, mintAmount);

        console.log("=== Phase 6b Periphery Suite setUp complete ===");
    }

    // =====================================================================
    //
    //   📦 测试组 A: ReyMulticall — 批量原子调用
    //
    //   核心设计:
    //     multicall:           严格模式, 一个失败全部回滚
    //     tryMulticall:        宽松模式, 部分失败不回滚
    //     multicallWithDeadline: 带时间限制的严格模式
    //
    // =====================================================================

    /// @notice A.1: multicall — 多步操作成功
    function test_Multicall_BatchSuccess() public {
        ReyMulticall.Call[] memory calls = new ReyMulticall.Call[](3);

        // 调用 1: increment
        calls[0] = ReyMulticall.Call({
            target: address(counter),
            callData: abi.encodeCall(SimpleCounter.increment, ()),
            value: 0
        });

        // 调用 2: incrementBy(5)
        calls[1] = ReyMulticall.Call({
            target: address(counter),
            callData: abi.encodeCall(SimpleCounter.incrementBy, (5)),
            value: 0
        });

        // 调用 3: increment
        calls[2] = ReyMulticall.Call({
            target: address(counter),
            callData: abi.encodeCall(SimpleCounter.increment, ()),
            value: 0
        });

        bytes[] memory results = multicall.multicall(calls);

        // 验证: 1 + 5 + 1 = 7
        assertEq(counter.count(), 7, "Counter should be 7 after batch");
        assertEq(results.length, 3, "Should return 3 results");

        // 验证每个返回值
        assertEq(abi.decode(results[0], (uint256)), 1, "First call returned 1");
        assertEq(abi.decode(results[1], (uint256)), 6, "Second call returned 6");
        assertEq(abi.decode(results[2], (uint256)), 7, "Third call returned 7");

        console.log("--- test_Multicall_BatchSuccess ---");
        console.log("  3 calls executed, counter =", counter.count());
    }

    /// @notice A.2: multicall — 中间步骤失败 → 全部回滚
    function test_Multicall_FailReverts() public {
        ReyMulticall.Call[] memory calls = new ReyMulticall.Call[](3);

        calls[0] = ReyMulticall.Call({
            target: address(counter),
            callData: abi.encodeCall(SimpleCounter.increment, ()),
            value: 0
        });

        // 第二步: 强制失败
        calls[1] = ReyMulticall.Call({
            target: address(counter),
            callData: abi.encodeCall(SimpleCounter.failAlways, ()),
            value: 0
        });

        calls[2] = ReyMulticall.Call({
            target: address(counter),
            callData: abi.encodeCall(SimpleCounter.increment, ()),
            value: 0
        });

        // 应该 revert, 并且传播原始 revert reason
        vm.expectRevert("SimpleCounter: FORCED_FAILURE");
        multicall.multicall(calls);

        // 由于回滚, counter 应该保持为 0
        assertEq(counter.count(), 0, "Counter should be 0 (all reverted)");

        console.log("--- test_Multicall_FailReverts ---");
        console.log("  Correctly reverted entire batch");
    }

    /// @notice A.3: tryMulticall — 部分失败不回滚
    function test_Multicall_TryPartialFail() public {
        ReyMulticall.Call[] memory calls = new ReyMulticall.Call[](3);

        calls[0] = ReyMulticall.Call({
            target: address(counter),
            callData: abi.encodeCall(SimpleCounter.increment, ()),
            value: 0
        });

        // 失败的调用
        calls[1] = ReyMulticall.Call({
            target: address(counter),
            callData: abi.encodeCall(SimpleCounter.failAlways, ()),
            value: 0
        });

        calls[2] = ReyMulticall.Call({
            target: address(counter),
            callData: abi.encodeCall(SimpleCounter.increment, ()),
            value: 0
        });

        (bool[] memory successes, bytes[] memory results) = multicall.tryMulticall(calls);

        // 调用 1 和 3 成功, 调用 2 失败
        assertTrue(successes[0], "Call 0 should succeed");
        assertFalse(successes[1], "Call 1 should fail");
        assertTrue(successes[2], "Call 2 should succeed");

        // counter = 1 + 0(失败) + 1 = 2
        assertEq(counter.count(), 2, "Counter should be 2 (partial success)");

        console.log("--- test_Multicall_TryPartialFail ---");
        console.log("  Calls: [success, fail, success]");
        console.log("  Counter:", counter.count());
    }

    /// @notice A.4: multicallWithDeadline — 过期回滚
    function test_Multicall_DeadlineExpired() public {
        ReyMulticall.Call[] memory calls = new ReyMulticall.Call[](1);
        calls[0] = ReyMulticall.Call({
            target: address(counter),
            callData: abi.encodeCall(SimpleCounter.increment, ()),
            value: 0
        });

        vm.expectRevert("ReyMulticall: EXPIRED");
        multicall.multicallWithDeadline(calls, block.timestamp - 1);

        console.log("--- test_Multicall_DeadlineExpired ---");
        console.log("  Correctly reverted with EXPIRED");
    }

    /// @notice A.5: multicall — 禁止自身调用 (防重入)
    function test_Multicall_RevertSelfCall() public {
        ReyMulticall.Call[] memory calls = new ReyMulticall.Call[](1);
        calls[0] = ReyMulticall.Call({
            target: address(multicall),  // 尝试调用自身!
            callData: abi.encodeCall(ReyMulticall.getCurrentBlockTimestamp, ()),
            value: 0
        });

        vm.expectRevert("ReyMulticall: SELF_CALL");
        multicall.multicall(calls);

        console.log("--- test_Multicall_RevertSelfCall ---");
        console.log("  Correctly prevented self-call");
    }

    // =====================================================================
    //
    //   ⚡ 测试组 B: ReyZap — 一键组合器
    //
    // =====================================================================

    /// @notice B.1: easyDeposit — 一键存入 ReyLend
    function test_Zap_EasyDeposit() public {
        uint256 amount = 5_000e18;

        vm.startPrank(alice);
        usdc.approve(address(zap), type(uint256).max);

        (address strategy, uint256 shares) = zap.easyDeposit(address(usdc), amount);
        vm.stopPrank();

        // 验证
        assertEq(strategy, address(lendingPool), "Strategy should be LendingPool");
        assertTrue(shares > 0, "Should receive rToken shares");
        assertEq(rTokenUSDC.balanceOf(alice), shares, "rTokens should be in alice's account");

        console.log("--- test_Zap_EasyDeposit ---");
        console.log("  Deposited:", amount / 1e18, "USDC");
        console.log("  Strategy :", strategy);
        console.log("  rUSDC    :", shares / 1e18);
    }

    /// @notice B.2: easyLP — 单币进入 LP
    function test_Zap_EasyLP() public {
        // 前提: 创建 USDC/DAI 池
        _addInitialLiquidity(alice, 100_000e18, 100_000e18);

        address pair = dexFactory.getPair(address(usdc), address(dai));
        uint256 zapAmount = 10_000e18;

        vm.startPrank(bob);
        usdc.approve(address(zap), type(uint256).max);

        uint256 usdcBefore = usdc.balanceOf(bob);
        uint256 lpAmount = zap.easyLP(address(usdc), zapAmount, pair);
        vm.stopPrank();

        assertTrue(lpAmount > 0, "Should receive LP tokens");

        // Bob 应该直接收到 LP Token (mint 给 msg.sender 即 bob)
        uint256 bobLP = ReyPair(pair).balanceOf(bob);
        assertTrue(bobLP > 0, "Bob should hold LP tokens");

        console.log("--- test_Zap_EasyLP ---");
        console.log("  Input   :", zapAmount / 1e18, "USDC");
        console.log("  LP rcvd :", lpAmount / 1e18);
    }

    /// @notice B.3: easyExit — LP → 单币退出
    function test_Zap_EasyExit() public {
        // 先通过 easyLP 进入
        _addInitialLiquidity(alice, 100_000e18, 100_000e18);

        address pair = dexFactory.getPair(address(usdc), address(dai));

        vm.startPrank(bob);
        usdc.approve(address(zap), type(uint256).max);
        uint256 lpAmount = zap.easyLP(address(usdc), 10_000e18, pair);

        // 现在退出
        uint256 bobLP = ReyPair(pair).balanceOf(bob);
        ReyPair(pair).approve(address(zap), type(uint256).max);

        uint256 usdcBefore = usdc.balanceOf(bob);
        uint256 amountOut = zap.easyExit(pair, bobLP, address(usdc));
        vm.stopPrank();

        assertTrue(amountOut > 0, "Should receive USDC back");
        uint256 usdcGot = usdc.balanceOf(bob) - usdcBefore;
        assertEq(usdcGot, amountOut, "USDC received should match return value");

        // 退出应该收到接近原始输入的金额 (减去手续费和滑点)
        assertTrue(amountOut > 9_000e18, "Should get back > 90% of input");

        console.log("--- test_Zap_EasyExit ---");
        console.log("  LP burned:", bobLP / 1e18);
        console.log("  USDC out :", amountOut / 1e18);
    }

    /// @notice B.4: easyDeposit — 不支持的代币 → revert
    function test_Zap_EasyDeposit_UnsupportedToken() public {
        MockERC20 randomToken = new MockERC20("Random", "RND", 18);
        randomToken.mint(alice, 1_000e18);

        vm.startPrank(alice);
        randomToken.approve(address(zap), type(uint256).max);

        vm.expectRevert("ReyZap: UNSUPPORTED_TOKEN");
        zap.easyDeposit(address(randomToken), 1_000e18);
        vm.stopPrank();

        console.log("--- test_Zap_EasyDeposit_UnsupportedToken ---");
        console.log("  Correctly reverted for unsupported token");
    }

    // =====================================================================
    //
    //   📊 测试组 C: ReyPositionHelper — 头寸管理
    //
    // =====================================================================

    /// @notice C.1: getPortfolioOverview — 查询全局资产
    function test_PositionHelper_GetPortfolio() public {
        // alice 存入 USDC 获得 rToken
        vm.startPrank(alice);
        usdc.approve(address(lendingPool), type(uint256).max);
        lendingPool.deposit(address(usdc), 10_000e18);
        vm.stopPrank();

        // 查询 alice 的资产概览
        ReyPositionHelper.PortfolioView memory portfolio =
            positionHelper.getPortfolioOverview(alice);

        assertTrue(portfolio.totalDepositValueUSD > 0, "Should have deposit value");
        assertEq(portfolio.totalDebtValueUSD, 0, "Should have no debt");
        assertTrue(portfolio.netWorthUSD > 0, "Should have positive net worth");
        assertEq(portfolio.healthFactor, type(uint256).max, "No debt -> infinite HF");

        console.log("--- test_PositionHelper_GetPortfolio ---");
        console.log("  Deposit USD:", portfolio.totalDepositValueUSD / 1e8);
        console.log("  Debt USD   :", portfolio.totalDebtValueUSD / 1e8);
        console.log("  Net Worth  :", portfolio.netWorthUSD / 1e8);
        console.log("  veREY      :", portfolio.veREYBalance / 1e18);
    }

    /// @notice C.2: getLPPosition — LP 头寸查询
    function test_PositionHelper_GetLPPosition() public {
        _addInitialLiquidity(alice, 10_000e18, 10_000e18);

        address pair = dexFactory.getPair(address(usdc), address(dai));

        ReyPositionHelper.LPPosition memory pos =
            positionHelper.getLPPosition(alice, pair);

        assertTrue(pos.lpBalance > 0, "Alice should have LP balance");
        assertEq(pos.pair, pair, "Pair address should match");
        assertTrue(pos.token0 != address(0), "Token0 should be set");
        assertTrue(pos.token1 != address(0), "Token1 should be set");

        console.log("--- test_PositionHelper_GetLPPosition ---");
        console.log("  LP balance:", pos.lpBalance / 1e18);
    }

    /// @notice C.3: getEffectiveLeverage — 有效杠杆
    function test_PositionHelper_EffectiveLeverage() public {
        // Alice 只有存款, 无债务 → 杠杆应为 1x
        vm.startPrank(alice);
        usdc.approve(address(lendingPool), type(uint256).max);
        lendingPool.deposit(address(usdc), 10_000e18);
        vm.stopPrank();

        uint256 leverage = positionHelper.getEffectiveLeverage(alice);
        // 无债务: leverage = totalAssets / (totalAssets - 0) = 1x
        assertEq(leverage, 1e18, "Should be 1x leverage with no debt");

        console.log("--- test_PositionHelper_EffectiveLeverage ---");
        console.log("  Effective leverage:", leverage / 1e18, "x");
    }

    /// @notice C.4: migratePosition — 金库间迁移
    function test_PositionHelper_MigratePosition() public {
        // 创建初始 LP 池
        _addInitialLiquidity(alice, 100_000e18, 100_000e18);

        address pair = dexFactory.getPair(address(usdc), address(dai));

        // 创建两个金库 (底层资产 = LP Token)
        BaseVault vaultImpl = new BaseVault();
        BaseVault vaultA = BaseVault(address(new UUPSProxy(
            address(vaultImpl),
            abi.encodeCall(BaseVault.initialize, (
                address(pair), address(veREY), owner,
                IReyVault.VaultTier.Stable, 0, "Vault A", "vA", owner
            ))
        )));
        BaseVault vaultB = BaseVault(address(new UUPSProxy(
            address(new BaseVault()),
            abi.encodeCall(BaseVault.initialize, (
                address(pair), address(veREY), owner,
                IReyVault.VaultTier.Growth, 0, "Vault B", "vB", owner
            ))
        )));

        // alice 存 LP 到 vaultA
        uint256 aliceLP = ReyPair(pair).balanceOf(alice);
        assertTrue(aliceLP > 0, "alice should have LP");

        vm.startPrank(alice);
        ReyPair(pair).approve(address(vaultA), type(uint256).max);
        uint256 sharesA = vaultA.deposit(aliceLP / 2, alice);
        assertTrue(sharesA > 0, "Should have vault A shares");

        // 迁移: vaultA → vaultB
        vaultA.approve(address(positionHelper), type(uint256).max);
        uint256 sharesB = positionHelper.migratePosition(
            address(vaultA), address(vaultB), sharesA
        );
        vm.stopPrank();

        assertTrue(sharesB > 0, "Should have vault B shares");
        assertEq(vaultA.balanceOf(alice), 0, "Should have 0 vault A shares");
        assertTrue(vaultB.balanceOf(alice) > 0, "Should have vault B shares");

        console.log("--- test_PositionHelper_MigratePosition ---");
        console.log("  Migrated from Vault A to Vault B");
        console.log("  Shares A (before):", sharesA / 1e18);
        console.log("  Shares B (after) :", sharesB / 1e18);
    }

    // =====================================================================
    //
    //   🔑 测试组 D: ReyAccountManager — 账户管理
    //
    // =====================================================================

    /// @notice D.1: approveAll — 一键授权所有核心模块
    function test_AccountManager_ApproveAll() public {
        vm.startPrank(alice);
        accountManager.approveAll(address(usdc));
        vm.stopPrank();

        // 验证: AccountManager 已将 USDC 授权给 LendingPool 和 Factory
        uint256 allowanceLP = usdc.allowance(address(accountManager), address(lendingPool));
        uint256 allowanceFac = usdc.allowance(address(accountManager), address(dexFactory));

        assertEq(allowanceLP, type(uint256).max, "Should approve LendingPool");
        assertEq(allowanceFac, type(uint256).max, "Should approve Factory");

        console.log("--- test_AccountManager_ApproveAll ---");
        console.log("  USDC approved for all core modules");
        console.log("  LP allowance :", allowanceLP);
        console.log("  Factory allow:", allowanceFac);
    }

    /// @notice D.2: revokeAll — 撤销所有授权
    function test_AccountManager_RevokeAll() public {
        // 先授权
        vm.startPrank(alice);
        accountManager.approveAll(address(usdc));

        // 再撤销
        accountManager.revokeAll(address(usdc));
        vm.stopPrank();

        uint256 allowanceLP = usdc.allowance(address(accountManager), address(lendingPool));
        assertEq(allowanceLP, 0, "Should revoke LendingPool allowance");

        console.log("--- test_AccountManager_RevokeAll ---");
        console.log("  All approvals revoked");
    }

    /// @notice D.3: createSubAccount — 创建子账户
    function test_AccountManager_CreateSubAccount() public {
        vm.startPrank(alice);

        address sub1 = accountManager.createSubAccount("Stable Strategy");
        address sub2 = accountManager.createSubAccount("Aggressive Strategy");
        vm.stopPrank();

        // 验证
        assertTrue(sub1 != address(0), "Sub account 1 should have address");
        assertTrue(sub2 != address(0), "Sub account 2 should have address");
        assertTrue(sub1 != sub2, "Sub accounts should have different addresses");

        assertEq(accountManager.subAccountCount(alice), 2, "Should have 2 sub accounts");

        // 查询子账户列表
        ReyAccountManager.SubAccount[] memory subs = accountManager.getSubAccounts(alice);
        assertEq(subs.length, 2, "Should return 2 sub accounts");
        assertEq(subs[0].account, sub1, "First sub account address");
        assertTrue(subs[0].isActive, "Should be active");

        console.log("--- test_AccountManager_CreateSubAccount ---");
        console.log("  Sub 1 (Stable)    :", sub1);
        console.log("  Sub 2 (Aggressive):", sub2);
    }

    /// @notice D.4: setSubAccountLimits — 设置子账户限额
    function test_AccountManager_SetLimits() public {
        vm.startPrank(alice);
        accountManager.createSubAccount("Leveraged Account");

        // 设置限额: 最大借款 $10,000, 最大杠杆 3x
        accountManager.setSubAccountLimits(0, 10_000e8, 3e18);
        vm.stopPrank();

        // 验证限额检查
        bool within = accountManager.checkSubAccountLimits(alice, 0, 5_000e8, 2e18);
        assertTrue(within, "Should be within limits");

        bool exceeded = accountManager.checkSubAccountLimits(alice, 0, 15_000e8, 2e18);
        assertFalse(exceeded, "Should exceed borrow limit");

        bool leverageExceeded = accountManager.checkSubAccountLimits(alice, 0, 5_000e8, 5e18);
        assertFalse(leverageExceeded, "Should exceed leverage limit");

        console.log("--- test_AccountManager_SetLimits ---");
        console.log("  Max borrow : $10,000");
        console.log("  Max leverage: 3x");
        console.log("  $5000, 2x  : within limits (ok)");
        console.log("  $15000, 2x : exceeds borrow (x)");
        console.log("  $5000, 5x  : exceeds leverage (x)");
    }

    /// @notice D.5: deactivateSubAccount — 停用子账户
    function test_AccountManager_DeactivateSubAccount() public {
        vm.startPrank(alice);
        accountManager.createSubAccount("Temp Account");

        // 设置限额并验证
        accountManager.setSubAccountLimits(0, 10_000e8, 3e18);

        bool withinBefore = accountManager.checkSubAccountLimits(alice, 0, 5_000e8, 2e18);
        assertTrue(withinBefore, "Should be within before deactivation");

        // 停用
        accountManager.deactivateSubAccount(0);
        vm.stopPrank();

        // 停用后, 所有限额检查应失败
        bool withinAfter = accountManager.checkSubAccountLimits(alice, 0, 5_000e8, 2e18);
        assertFalse(withinAfter, "Should fail after deactivation");

        console.log("--- test_AccountManager_DeactivateSubAccount ---");
        console.log("  Deactivated successfully, all checks fail");
    }

    /// @notice D.6: 核心模块管理 (添加/移除)
    function test_AccountManager_ModuleManagement() public {
        // 初始: 2 个模块 (lendingPool + factory)
        assertEq(accountManager.coreModuleCount(), 2, "Should start with 2 modules");

        // 添加新模块
        accountManager.addCoreModule(address(mockOptions));
        assertEq(accountManager.coreModuleCount(), 3, "Should have 3 modules");
        assertTrue(accountManager.isCoreModule(address(mockOptions)), "Options should be module");

        // 移除模块
        accountManager.removeCoreModule(address(mockOptions));
        assertEq(accountManager.coreModuleCount(), 2, "Should have 2 modules again");
        assertFalse(accountManager.isCoreModule(address(mockOptions)), "Options removed");

        console.log("--- test_AccountManager_ModuleManagement ---");
        console.log("  Add/remove core modules works correctly");
    }

    // =====================================================================
    //
    //   🔒 测试组 E: 边界条件和安全性
    //
    // =====================================================================

    /// @notice E.1: Zap 零金额 → revert
    function test_Zap_RevertZeroAmount() public {
        vm.startPrank(alice);
        vm.expectRevert("ReyZap: ZERO_AMOUNT");
        zap.easyDeposit(address(usdc), 0);
        vm.stopPrank();
    }

    /// @notice E.2: Multicall 零地址 target → revert
    function test_Multicall_RevertZeroTarget() public {
        ReyMulticall.Call[] memory calls = new ReyMulticall.Call[](1);
        calls[0] = ReyMulticall.Call({
            target: address(0),
            callData: "",
            value: 0
        });

        vm.expectRevert("ReyMulticall: ZERO_TARGET");
        multicall.multicall(calls);
    }

    /// @notice E.3: AccountManager — 非 owner 不能添加模块
    function test_AccountManager_OnlyOwner() public {
        vm.startPrank(alice);
        vm.expectRevert();  // OwnableUnauthorizedAccount
        accountManager.addCoreModule(address(1));
        vm.stopPrank();
    }

    /// @notice E.4: Zap 合约不应持有代币 (无状态验证)
    function test_Zap_NoLeftoverTokens() public {
        _addInitialLiquidity(alice, 100_000e18, 100_000e18);

        address pair = dexFactory.getPair(address(usdc), address(dai));

        vm.startPrank(bob);
        usdc.approve(address(zap), type(uint256).max);
        zap.easyLP(address(usdc), 10_000e18, pair);
        vm.stopPrank();

        // Zap 不应持有任何代币
        assertEq(usdc.balanceOf(address(zap)), 0, "Zap should hold 0 USDC");
        assertEq(dai.balanceOf(address(zap)), 0, "Zap should hold 0 DAI");

        console.log("--- test_Zap_NoLeftoverTokens ---");
        console.log("  Zap is stateless (ok)");
    }

    /// @notice E.5: PositionHelper — 迁移资产不匹配 → revert
    function test_PositionHelper_MigrateAssetMismatch() public {
        _addInitialLiquidity(alice, 100_000e18, 100_000e18);

        address pair = dexFactory.getPair(address(usdc), address(dai));

        // 创建两个不同底层资产的金库
        BaseVault vaultLPImpl = new BaseVault();
        BaseVault vaultLP = BaseVault(address(new UUPSProxy(
            address(vaultLPImpl),
            abi.encodeCall(BaseVault.initialize, (
                address(pair), address(veREY), owner,
                IReyVault.VaultTier.Stable, 0, "LP Vault", "vLP", owner
            ))
        )));

        BaseVault vaultUSDCImpl = new BaseVault();
        BaseVault vaultUSDC = BaseVault(address(new UUPSProxy(
            address(vaultUSDCImpl),
            abi.encodeCall(BaseVault.initialize, (
                address(usdc), address(veREY), owner,
                IReyVault.VaultTier.Stable, 0, "USDC Vault", "vUSDC", owner
            ))
        )));

        // 存入 LP 到 vaultLP
        vm.startPrank(alice);
        uint256 lp = ReyPair(pair).balanceOf(alice);
        ReyPair(pair).approve(address(vaultLP), type(uint256).max);
        uint256 shares = vaultLP.deposit(lp / 2, alice);

        // 尝试迁移到 USDC vault (资产不匹配)
        vaultLP.approve(address(positionHelper), type(uint256).max);

        vm.expectRevert("ReyPositionHelper: ASSET_MISMATCH");
        positionHelper.migratePosition(address(vaultLP), address(vaultUSDC), shares);
        vm.stopPrank();

        console.log("--- test_PositionHelper_MigrateAssetMismatch ---");
        console.log("  Correctly prevented cross-asset migration");
    }

    // =====================================================================
    //  辅助函数
    // =====================================================================

    /// @dev 创建初始 USDC/DAI 流动性
    function _addInitialLiquidity(address user, uint256 amountA, uint256 amountB) internal {
        // 手动添加流动性: 创建 pair → 转 token → mint LP
        address pair = dexFactory.getPair(address(usdc), address(dai));
        if (pair == address(0)) {
            pair = dexFactory.createPair(address(usdc), address(dai));
        }

        vm.startPrank(user);
        usdc.transfer(pair, amountA);
        dai.transfer(pair, amountB);
        ReyPair(pair).mint(user);
        vm.stopPrank();
    }
}
