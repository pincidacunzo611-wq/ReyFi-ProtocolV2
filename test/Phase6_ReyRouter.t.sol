// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "forge-std/console.sol";

// =====================================================================
//  导入被测试合约 — 外围层 (Periphery)
// =====================================================================
import {ReyRouter} from "../src/periphery/ReyRouter.sol";
import {IReyRouter} from "../src/interfaces/IReyRouter.sol";

// DEX 核心
import {ReyFactory} from "../src/dex/ReyFactory.sol";
import {ReyPair} from "../src/dex/ReyPair.sol";

// 借贷核心
import {LendingPool} from "../src/lending/LendingPool.sol";
import {RToken} from "../src/lending/RToken.sol";
import {DebtToken} from "../src/lending/DebtToken.sol";
import {InterestRateModel} from "../src/lending/InterestRateModel.sol";

// 核心代币
import {ReyToken} from "../src/core/ReyToken.sol";
import {VeREY} from "../src/core/VeREY.sol";

// 金库
import {BaseVault} from "../src/vault/BaseVault.sol";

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
//   📘 Phase 6 测试: ReyRouter 外围层 (Periphery)
//
//   测试 ReyRouter 作为统一入口路由的核心功能:
//     Part A — DEX 操作:
//       1. addLiquidity (添加流动性)
//       2. swapExactTokensForTokens (精确输入兑换)
//       3. removeLiquidity (移除流动性)
//       4. getAmountOut / getAmountsOut (价格计算)
//
//     Part B — 借贷操作:
//       5. lendDeposit (一步存款)
//       6. lendDepositAndEnable (存款+启用抵押)
//       7. lendRepayAndWithdraw (还款+取回)
//
//     Part C — 跨模块组合操作:
//       8. zapIntoVault (单币 → LP → 金库)
//
//     Part D — 边界条件:
//       9. deadline 过期测试
//      10. 零金额测试
//
// =====================================================================

// =====================================================================
//  Mock 合约 — 用于测试跨模块组合操作
// =====================================================================

/// @dev 简易 WETH Mock
contract MockWETH {
    string public name = "Wrapped Ether";
    string public symbol = "WETH";
    uint8 public decimals = 18;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function withdraw(uint256 amount) external {
        require(balanceOf[msg.sender] >= amount, "WETH: insufficient");
        balanceOf[msg.sender] -= amount;
        payable(msg.sender).transfer(amount);
    }

    function totalSupply() external view returns (uint256) {
        return address(this).balance;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "WETH: insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "WETH: insufficient");
        if (msg.sender != from) {
            require(allowance[from][msg.sender] >= amount, "WETH: allowance");
            allowance[from][msg.sender] -= amount;
        }
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    receive() external payable {
        balanceOf[msg.sender] += msg.value;
    }
}

/// @dev 简易 ERC20 Mock (用于测试代币)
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

/// @dev Mock 价格预言机
contract MockPriceOracle is IPriceOracle {
    mapping(address => uint256) public prices;

    function setPrice(address asset, uint256 price) external {
        prices[asset] = price;
    }

    function getPrice(address asset) external view override returns (uint256) {
        return prices[asset];
    }

    function getPriceWithValidity(address asset) external view override returns (uint256 price, bool isValid) {
        return (prices[asset], prices[asset] > 0);
    }

    function setAssetSource(address, address) external override {}
}

/// @dev Mock 风险引擎
contract MockRiskEngine is IRiskEngine {
    mapping(address => AssetConfig) public _configs;

    function setConfig(
        address asset,
        uint256 ltv,
        uint256 liquidationThreshold,
        uint256 liquidationPenalty,
        bool isBorrowable
    ) external {
        _configs[asset] = AssetConfig({
            ltv: ltv,
            liquidationThreshold: liquidationThreshold,
            liquidationPenalty: liquidationPenalty,
            borrowCap: 0,
            supplyCap: 0,
            isActive: true,
            isBorrowable: isBorrowable,
            isCollateral: true
        });
    }

    function getAssetConfig(address asset) external view override returns (AssetConfig memory) {
        return _configs[asset];
    }

    function isModulePaused(address) external pure override returns (bool) {
        return false;
    }

    function isGlobalPaused() external pure override returns (bool) {
        return false;
    }

    function getLeverageTier(uint256) external pure override returns (uint256) {
        return 2;
    }

    function getGracePeriod(uint256) external pure override returns (uint256) {
        return 0;
    }
}

/// @dev Mock Options (不执行实际操作)
contract MockOptions is IReyOptions {
    function buyOption(OptionType, address, address, uint256, uint256, uint256)
        external pure override returns (uint256 optionId, uint256 premium) {
        return (1, 0);
    }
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

/// @dev Mock Futures (不执行实际操作)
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

/// @dev Mock Bonds (不执行实际操作)
contract MockBonds is IReyBonds {
    function createSeries(address, BondTier, uint256, uint256, uint256)
        external pure override returns (uint256) { return 1; }
    function purchaseBond(uint256, uint256) external pure override returns (uint256) { return 1; }
    function redeemBond(uint256) external pure override returns (uint256) { return 0; }
    function getSeries(uint256) external pure override returns (BondSeries memory s) {
        // 返回一个有效的 series
        s.underlying = address(0); // 调用者需要自行设置
        return s;
    }
    function getBondData(uint256) external pure override returns (BondData memory d) { return d; }
    function calculatePayout(uint256) external pure override returns (uint256) { return 0; }
    function isMatured(uint256) external pure override returns (bool) { return false; }
}

// =====================================================================
//  测试合约
// =====================================================================
contract Phase6_ReyRouter_Test is Test {
    // =====================================================================
    //  状态变量
    // =====================================================================

    // 外围层
    ReyRouter public router;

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

        // ---- 部署基础代币 ----
        usdc = new MockERC20("USD Coin", "USDC", 18);
        dai = new MockERC20("Dai", "DAI", 18);
        weth = new MockWETH();

        // ---- 部署核心代币 ----
        reyToken = new ReyToken(alice, bob, owner, owner, owner, owner);

        VeREY veREYImpl = new VeREY();
        veREY = VeREY(address(new UUPSProxy(
            address(veREYImpl),
            abi.encodeCall(VeREY.initialize, (address(reyToken), owner))
        )));

        // ---- 部署 DEX 工厂 ----
        dexFactory = new ReyFactory(owner);

        // ---- 部署借贷基础设施 ----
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

        // ---- rToken & DebtToken for USDC ----
        RToken rTokenUSDCImpl = new RToken();
        rTokenUSDC = RToken(address(new UUPSProxy(
            address(rTokenUSDCImpl),
            abi.encodeCall(RToken.initialize, ("ReyFi USDC", "rUSDC", address(usdc), address(lendingPool), owner))
        )));

        DebtToken debtTokenUSDCImpl = new DebtToken();
        debtTokenUSDC = DebtToken(address(new UUPSProxy(
            address(debtTokenUSDCImpl),
            abi.encodeCall(DebtToken.initialize, ("Debt USDC", "dUSDC", address(usdc), address(lendingPool), owner))
        )));

        // ---- rToken & DebtToken for DAI ----
        RToken rTokenDAIImpl = new RToken();
        rTokenDAI = RToken(address(new UUPSProxy(
            address(rTokenDAIImpl),
            abi.encodeCall(RToken.initialize, ("ReyFi DAI", "rDAI", address(dai), address(lendingPool), owner))
        )));

        DebtToken debtTokenDAIImpl = new DebtToken();
        debtTokenDAI = DebtToken(address(new UUPSProxy(
            address(debtTokenDAIImpl),
            abi.encodeCall(DebtToken.initialize, ("Debt DAI", "dDAI", address(dai), address(lendingPool), owner))
        )));

        // ---- 创建借贷市场 ----
        lendingPool.createMarket(address(usdc), address(rTokenUSDC), address(debtTokenUSDC), address(irm), 1000);
        lendingPool.createMarket(address(dai), address(rTokenDAI), address(debtTokenDAI), address(irm), 1000);

        // ---- 配置风险参数 ----
        oracle.setPrice(address(usdc), 1e8);  // USDC = $1
        oracle.setPrice(address(dai), 1e8);   // DAI = $1

        riskEngine.setConfig(address(usdc), 8000, 8500, 500, true);  // 80% LTV
        riskEngine.setConfig(address(dai), 7500, 8000, 500, true);   // 75% LTV

        // ---- 部署 Mock 模块 ----
        mockOptions = new MockOptions();
        mockFutures = new MockFutures();
        mockBonds = new MockBonds();

        // ---- 部署 ReyRouter (外围层) ----
        router = new ReyRouter(
            address(dexFactory),    // factory
            address(weth),          // WETH
            address(lendingPool),   // lendingPool
            address(mockOptions),   // optionsMarket
            address(mockFutures),   // futuresMarket
            address(mockBonds),     // bondFactory
            address(veREY),         // veREY
            address(reyToken)       // reyToken
        );

        // ---- 分发测试代币 ----
        uint256 mintAmount = 1_000_000e18;
        usdc.mint(alice, mintAmount);
        usdc.mint(bob, mintAmount);
        dai.mint(alice, mintAmount);
        dai.mint(bob, mintAmount);

        // 为 LendingPool 铸造充足供应 (用于借贷测试)
        usdc.mint(address(lendingPool), 10_000_000e18);
        dai.mint(address(lendingPool), 10_000_000e18);

        console.log("=== Phase 6 ReyRouter setUp complete ===");
        console.log("  Router  :", address(router));
        console.log("  Factory :", address(dexFactory));
        console.log("  LendPool:", address(lendingPool));
    }

    // =====================================================================
    //
    //   🔄 测试组 1: DEX 操作 — 添加流动性 (addLiquidity)
    //
    //   核心流程:
    //     1. 用户 approve Router
    //     2. Router 从用户转入代币 → 直接发往 Pair
    //     3. Pair.mint() 铸造 LP Token 给用户
    //
    //   验证:
    //     - LP Token 正确铸造给接收者
    //     - 代币从用户转出正确数量
    //     - 首次添加时创建交易对
    //
    // =====================================================================

    /// @notice 测试 1.1: 添加流动性 — 首次添加 (创建交易对)
    function test_Router_AddLiquidity_FirstTime() public {
        uint256 amountA = 10_000e18;
        uint256 amountB = 10_000e18;

        // alice 授权 Router
        vm.startPrank(alice);
        usdc.approve(address(router), type(uint256).max);
        dai.approve(address(router), type(uint256).max);

        uint256 usdcBefore = usdc.balanceOf(alice);
        uint256 daiBefore = dai.balanceOf(alice);

        // 添加流动性 (会自动创建交易对)
        (uint256 amountUsdc, uint256 amountDai, uint256 liquidity) = router.addLiquidity(
            address(usdc), address(dai),
            amountA, amountB,
            0, 0,                    // amountMin = 0 (首次无滑点)
            alice,
            block.timestamp + 1000   // deadline
        );
        vm.stopPrank();

        // 验证
        assertTrue(liquidity > 0, "Should mint LP tokens");
        assertEq(amountUsdc, amountA, "Should use desired A amount (first add)");
        assertEq(amountDai, amountB, "Should use desired B amount (first add)");

        // 验证代币已从 alice 扣除
        assertEq(usdc.balanceOf(alice), usdcBefore - amountUsdc, "USDC deducted from alice");
        assertEq(dai.balanceOf(alice), daiBefore - amountDai, "DAI deducted from alice");

        // 验证交易对已创建
        address pair = dexFactory.getPair(address(usdc), address(dai));
        assertTrue(pair != address(0), "Pair should be created");

        console.log("--- test_Router_AddLiquidity_FirstTime ---");
        console.log("  USDC added  :", amountUsdc / 1e18);
        console.log("  DAI added   :", amountDai / 1e18);
        console.log("  LP received :", liquidity / 1e18);
        console.log("  Pair address:", pair);
    }

    /// @notice 测试 1.2: 添加流动性 — 第二次添加 (比例计算)
    function test_Router_AddLiquidity_SecondTime() public {
        // 先创建初始流动性
        _addInitialLiquidity(alice, 10_000e18, 10_000e18);

        // bob 第二次添加 (不同数量, 但比例匹配)
        vm.startPrank(bob);
        usdc.approve(address(router), type(uint256).max);
        dai.approve(address(router), type(uint256).max);

        (uint256 amountUsdc, uint256 amountDai, uint256 liquidity) = router.addLiquidity(
            address(usdc), address(dai),
            5_000e18, 5_000e18,
            4_900e18, 4_900e18,  // 允许 2% 滑点
            bob,
            block.timestamp + 1000
        );
        vm.stopPrank();

        assertTrue(liquidity > 0, "Should mint LP tokens for second add");
        assertEq(amountUsdc, 5_000e18, "Should match 1:1 ratio exactly");
        assertEq(amountDai, 5_000e18, "Should match 1:1 ratio exactly");

        console.log("--- test_Router_AddLiquidity_SecondTime ---");
        console.log("  LP received:", liquidity / 1e18);
    }

    // =====================================================================
    //
    //   💱 测试组 2: DEX 操作 — Swap
    //
    //   核心流程:
    //     1. 计算路径上每一跳的输出量 (含 0.3% 手续费)
    //     2. 将输入代币发送到第一个 Pair
    //     3. 沿路径传递兑换结果
    //
    //   ⭐ 关键公式 (恒定乘积):
    //     amountOut = (amountIn × 997 × reserveOut) / (reserveIn × 1000 + amountIn × 997)
    //     手续费: 0.3% = 3/1000
    //
    // =====================================================================

    /// @notice 测试 2.1: 精确输入兑换 (swapExactTokensForTokens)
    function test_Router_SwapExactTokensForTokens() public {
        _addInitialLiquidity(alice, 10_000e18, 10_000e18);

        uint256 swapAmount = 1_000e18;

        vm.startPrank(bob);
        usdc.approve(address(router), type(uint256).max);

        address[] memory path = new address[](2);
        path[0] = address(usdc);
        path[1] = address(dai);

        uint256 daiBefore = dai.balanceOf(bob);

        uint256[] memory amounts = router.swapExactTokensForTokens(
            swapAmount,
            0,           // amountOutMin = 0 (仅测试)
            path,
            bob,
            block.timestamp + 1000
        );
        vm.stopPrank();

        uint256 daiReceived = dai.balanceOf(bob) - daiBefore;
        assertEq(daiReceived, amounts[1], "DAI received should match amounts[1]");
        assertTrue(daiReceived > 0, "Should receive DAI");

        // 验证: 输入 1000, 池子 10000:10000, 手续费 0.3%
        // amountOut = (1000 × 997 × 10000) / (10000 × 1000 + 1000 × 997)
        //           = 9_970_000 / 10_997 ≈ 906.6
        assertTrue(daiReceived > 900e18 && daiReceived < 915e18,
            "Output should be ~906 DAI (with 0.3% fee)");

        console.log("--- test_Router_SwapExactTokensForTokens ---");
        console.log("  USDC in    :", swapAmount / 1e18);
        console.log("  DAI out    :", daiReceived / 1e18);
        console.log("  Price impact: ~", (1000 - daiReceived / 1e18) * 100 / 1000, "%");
    }

    // =====================================================================
    //
    //   📊 测试组 3: 价格计算 (View Functions)
    //
    // =====================================================================

    /// @notice 测试 3.1: getAmountOut — 恒定乘积公式验证
    function test_Router_GetAmountOut() public view {
        // amountOut = (amountIn × 997 × reserveOut) / (reserveIn × 1000 + amountIn × 997)
        uint256 amountIn = 100e18;
        uint256 reserveIn = 1000e18;
        uint256 reserveOut = 1000e18;

        uint256 amountOut = router.getAmountOut(amountIn, reserveIn, reserveOut);

        // 手动计算: (100 × 997 × 1000) / (1000 × 1000 + 100 × 997)
        //         = 99_700_000 / 1_099_700 ≈ 90.66
        uint256 expected = (amountIn * 997 * reserveOut) / (reserveIn * 1000 + amountIn * 997);
        assertEq(amountOut, expected, "getAmountOut formula mismatch");

        console.log("--- test_Router_GetAmountOut ---");
        console.log("  Input: 100, Reserves: 1000:1000");
        console.log("  Output:", amountOut / 1e18);
    }

    /// @notice 测试 3.2: getAmountIn — 反向计算
    function test_Router_GetAmountIn() public view {
        uint256 amountOut = 90e18;
        uint256 reserveIn = 1000e18;
        uint256 reserveOut = 1000e18;

        uint256 amountIn = router.getAmountIn(amountOut, reserveIn, reserveOut);

        // 验证: 用 amountIn 再计算 amountOut, 应该 >= 90
        uint256 verifyOut = router.getAmountOut(amountIn, reserveIn, reserveOut);
        assertTrue(verifyOut >= amountOut, "Roundtrip: getAmountOut(getAmountIn(x)) >= x");

        console.log("--- test_Router_GetAmountIn ---");
        console.log("  Desired output: 90");
        console.log("  Required input:", amountIn / 1e18);
        console.log("  Verified output:", verifyOut / 1e18);
    }

    // =====================================================================
    //
    //   📉 测试组 4: DEX 操作 — 移除流动性
    //
    // =====================================================================

    /// @notice 测试 4.1: 移除流动性
    function test_Router_RemoveLiquidity() public {
        // 添加初始流动性
        _addInitialLiquidity(alice, 10_000e18, 10_000e18);

        address pair = dexFactory.getPair(address(usdc), address(dai));
        uint256 lpBalance = ReyPair(pair).balanceOf(alice);
        assertTrue(lpBalance > 0, "Alice should have LP tokens");

        // 移除一半流动性
        uint256 removeAmount = lpBalance / 2;

        vm.startPrank(alice);
        ReyPair(pair).approve(address(router), type(uint256).max);

        uint256 usdcBefore = usdc.balanceOf(alice);
        uint256 daiBefore = dai.balanceOf(alice);

        (uint256 amountUsdc, uint256 amountDai) = router.removeLiquidity(
            address(usdc), address(dai),
            removeAmount,
            0, 0,       // amountMin
            alice,
            block.timestamp + 1000
        );
        vm.stopPrank();

        assertTrue(amountUsdc > 0, "Should receive USDC back");
        assertTrue(amountDai > 0, "Should receive DAI back");

        // 移除一半应该得到约一半的初始存入
        assertTrue(amountUsdc > 4_000e18 && amountUsdc < 6_000e18,
            "Should get ~half of USDC");

        console.log("--- test_Router_RemoveLiquidity ---");
        console.log("  LP burned :", removeAmount / 1e18);
        console.log("  USDC back :", amountUsdc / 1e18);
        console.log("  DAI back  :", amountDai / 1e18);
    }

    // =====================================================================
    //
    //   🏦 测试组 5: 借贷操作 — lendDeposit
    //
    //   核心流程:
    //     1. 用户 approve Router
    //     2. Router 从用户转入 asset
    //     3. Router approve LendingPool
    //     4. Router 调用 LendingPool.deposit() → rToken 铸给 Router
    //     5. Router 将 rToken 转给用户
    //
    //   关键: LendingPool.deposit() 使用 msg.sender (= Router)
    //         所以 Router 需要做中转
    //
    // =====================================================================

    /// @notice 测试 5.1: 一步存款 (lendDeposit)
    function test_Router_LendDeposit() public {
        uint256 depositAmount = 1_000e18;

        vm.startPrank(alice);
        usdc.approve(address(router), type(uint256).max);

        uint256 usdcBefore = usdc.balanceOf(alice);
        uint256 rTokenBefore = rTokenUSDC.balanceOf(alice);

        router.lendDeposit(address(usdc), depositAmount);
        vm.stopPrank();

        uint256 rTokenReceived = rTokenUSDC.balanceOf(alice) - rTokenBefore;

        // 验证
        assertEq(usdc.balanceOf(alice), usdcBefore - depositAmount, "USDC deducted from alice");
        assertTrue(rTokenReceived > 0, "Should receive rTokens");
        assertEq(rTokenReceived, depositAmount, "First deposit: rToken = underlying 1:1");

        console.log("--- test_Router_LendDeposit ---");
        console.log("  USDC deposited:", depositAmount / 1e18);
        console.log("  rUSDC received:", rTokenReceived / 1e18);
    }

    /// @notice 测试 5.2: 存款+启用抵押 (lendDepositAndEnable)
    function test_Router_LendDepositAndEnable() public {
        uint256 depositAmount = 5_000e18;

        vm.startPrank(alice);
        usdc.approve(address(router), type(uint256).max);

        router.lendDepositAndEnable(address(usdc), depositAmount);
        vm.stopPrank();

        // 验证 rToken 到达 alice
        uint256 rTokenBalance = rTokenUSDC.balanceOf(alice);
        assertTrue(rTokenBalance > 0, "Should receive rTokens");

        console.log("--- test_Router_LendDepositAndEnable ---");
        console.log("  Deposited:", depositAmount / 1e18, "USDC");
        console.log("  rUSDC bal:", rTokenBalance / 1e18);
        console.log("  Note: User needs to call toggleCollateral separately");
    }

    /// @notice 测试 5.3: 还款+取回 (lendRepayAndWithdraw)
    /// @dev 需要先通过 Router 存款, 然后模拟借贷场景
    function test_Router_LendRepayAndWithdraw() public {
        // 1. alice 通过 Router 存款 USDC
        uint256 depositAmount = 10_000e18;

        vm.startPrank(alice);
        usdc.approve(address(router), type(uint256).max);
        router.lendDeposit(address(usdc), depositAmount);
        vm.stopPrank();

        uint256 rTokenBalance = rTokenUSDC.balanceOf(alice);
        assertTrue(rTokenBalance > 0, "Should have rTokens after deposit");

        // 2. 测试仅取回 (无借贷, 仅 withdraw)
        uint256 withdrawRTokenAmount = rTokenBalance / 2;

        vm.startPrank(alice);
        rTokenUSDC.approve(address(router), type(uint256).max);

        uint256 usdcBefore = usdc.balanceOf(alice);

        router.lendRepayAndWithdraw(
            address(usdc), 0,                    // 不还款
            address(usdc), withdrawRTokenAmount   // 取回一半 rToken
        );
        vm.stopPrank();

        uint256 usdcReturned = usdc.balanceOf(alice) - usdcBefore;
        assertTrue(usdcReturned > 0, "Should receive USDC back");

        console.log("--- test_Router_LendRepayAndWithdraw ---");
        console.log("  rToken withdrawn:", withdrawRTokenAmount / 1e18);
        console.log("  USDC returned   :", usdcReturned / 1e18);
    }

    // =====================================================================
    //
    //   🎯 测试组 6: 跨模块组合操作 — zapIntoVault
    //
    //   核心流程 (单笔原子交易):
    //     1. 用户给 Router 发送 USDC
    //     2. Router swap 一半 USDC → DAI
    //     3. Router 用 USDC + DAI 添加 LP
    //     4. Router 将 LP Token 存入 Vault
    //     5. Vault 份额 (vToken) 发给用户
    //
    //   简化版: 用户只需持有单一代币, 就能进入 LP 金库
    //
    // =====================================================================

    /// @notice 测试 6.1: zapIntoVault — 单币进入 LP 金库
    function test_Router_ZapIntoVault() public {
        // 前置: 创建 USDC/DAI 流动性池 (提供深度)
        _addInitialLiquidity(alice, 100_000e18, 100_000e18);

        // 部署一个 BaseVault (底层资产 = USDC/DAI LP Token)
        address pair = dexFactory.getPair(address(usdc), address(dai));

        BaseVault vaultImpl = new BaseVault();
        BaseVault vault = BaseVault(address(new UUPSProxy(
            address(vaultImpl),
            abi.encodeCall(BaseVault.initialize, (
                address(pair),       // underlying = LP Token
                address(veREY),
                owner,               // feeReceiver
                IReyVault.VaultTier.Stable,
                0,                   // minVeREY = 0
                "ReyFi USDC/DAI LP Vault",
                "vLP-USDC-DAI",
                owner
            ))
        )));

        // bob 使用 zapIntoVault 一步进入金库
        uint256 zapAmount = 10_000e18;  // 10,000 USDC

        vm.startPrank(bob);
        usdc.approve(address(router), type(uint256).max);

        uint256 usdcBefore = usdc.balanceOf(bob);

        uint256 vaultShares = router.zapIntoVault(
            address(usdc),       // inputToken
            zapAmount,
            address(usdc),       // tokenA
            address(dai),        // tokenB
            address(vault),      // vault
            0,                   // minLPOut = 0 (仅测试)
            block.timestamp + 1000
        );
        vm.stopPrank();

        // 验证
        assertTrue(vaultShares > 0, "Should receive vault shares");
        uint256 usdcDeducted = usdcBefore - usdc.balanceOf(bob);
        // 可能有少量 dust 退回, 总扣除应接近 zapAmount
        assertTrue(usdcDeducted > zapAmount * 95 / 100,
            "Should deduct ~95%+ of zapAmount");

        // 验证 vault 份额属于 bob
        uint256 bobShares = vault.balanceOf(bob);
        assertEq(bobShares, vaultShares, "Vault shares should be in bob's account");

        console.log("--- test_Router_ZapIntoVault ---");
        console.log("  Input      :", zapAmount / 1e18, "USDC");
        console.log("  Vault shares:", vaultShares / 1e18);
        console.log("  USDC used  :", usdcDeducted / 1e18);

        // 检查是否有 dust 退回
        uint256 usdcDust = usdc.balanceOf(bob) - (1_000_000e18 - usdcDeducted);
        uint256 daiDust = dai.balanceOf(bob) - 1_000_000e18;
        console.log("  USDC dust  :", usdcDust);
        console.log("  DAI dust   :", daiDust);
    }

    // =====================================================================
    //
    //   🚫 测试组 7: 边界条件
    //
    // =====================================================================

    /// @notice 测试 7.1: deadline 过期 → revert
    function test_Router_RevertWhen_Expired() public {
        vm.startPrank(alice);
        usdc.approve(address(router), type(uint256).max);
        dai.approve(address(router), type(uint256).max);

        vm.expectRevert("ReyRouter: EXPIRED");
        router.addLiquidity(
            address(usdc), address(dai),
            1000e18, 1000e18,
            0, 0,
            alice,
            block.timestamp - 1   // 已过期的 deadline!
        );
        vm.stopPrank();

        console.log("--- test_Router_RevertWhen_Expired ---");
        console.log("  Correctly reverted with EXPIRED");
    }

    /// @notice 测试 7.2: 零金额存款 → revert
    function test_Router_RevertWhen_ZeroAmount() public {
        vm.startPrank(alice);
        usdc.approve(address(router), type(uint256).max);

        vm.expectRevert("ReyRouter: ZERO_AMOUNT");
        router.lendDeposit(address(usdc), 0);
        vm.stopPrank();

        console.log("--- test_Router_RevertWhen_ZeroAmount ---");
        console.log("  Correctly reverted with ZERO_AMOUNT");
    }

    /// @notice 测试 7.3: zapIntoVault — inputToken 不在交易对中 → revert
    function test_Router_RevertWhen_InputNotInPair() public {
        _addInitialLiquidity(alice, 10_000e18, 10_000e18);

        MockERC20 randomToken = new MockERC20("Random", "RND", 18);
        randomToken.mint(bob, 1_000e18);

        vm.startPrank(bob);
        randomToken.approve(address(router), type(uint256).max);

        vm.expectRevert("ReyRouter: INPUT_NOT_IN_PAIR");
        router.zapIntoVault(
            address(randomToken),  // 不属于 USDC/DAI 对
            1_000e18,
            address(usdc),
            address(dai),
            address(1),  // 假地址
            0,
            block.timestamp + 1000
        );
        vm.stopPrank();

        console.log("--- test_Router_RevertWhen_InputNotInPair ---");
        console.log("  Correctly reverted with INPUT_NOT_IN_PAIR");
    }

    /// @notice 测试 7.4: 构造函数零地址 → revert
    function test_Router_RevertWhen_ZeroAddress_Constructor() public {
        vm.expectRevert("ReyRouter: ZERO_ADDRESS");
        new ReyRouter(
            address(0),             // factory = 0 ← 应该 revert
            address(weth),
            address(lendingPool),
            address(mockOptions),
            address(mockFutures),
            address(mockBonds),
            address(veREY),
            address(reyToken)
        );

        console.log("--- test_Router_RevertWhen_ZeroAddress ---");
        console.log("  Correctly reverted with ZERO_ADDRESS");
    }

    // =====================================================================
    //
    //   🔍 测试组 8: Router 无状态性验证
    //
    // =====================================================================

    /// @notice 测试 8.1: Router 交易后不应持有任何代币
    function test_Router_NoLeftoverTokens() public {
        // 通过 Router 添加流动性
        _addInitialLiquidity(alice, 10_000e18, 10_000e18);

        // 验证 Router 不持有任何代币
        assertEq(usdc.balanceOf(address(router)), 0, "Router should hold 0 USDC");
        assertEq(dai.balanceOf(address(router)), 0, "Router should hold 0 DAI");

        // 通过 Router 存款
        vm.startPrank(bob);
        usdc.approve(address(router), type(uint256).max);
        router.lendDeposit(address(usdc), 5_000e18);
        vm.stopPrank();

        // 验证 Router 不持有任何代币
        assertEq(usdc.balanceOf(address(router)), 0, "Router should hold 0 USDC after deposit");
        assertEq(rTokenUSDC.balanceOf(address(router)), 0, "Router should hold 0 rUSDC after deposit");

        console.log("--- test_Router_NoLeftoverTokens ---");
        console.log("  Router USDC balance: 0 (correct)");
        console.log("  Router rUSDC balance: 0 (correct)");
        console.log("  Router is stateless (ok)");
    }

    // =====================================================================
    //  辅助函数
    // =====================================================================

    /// @dev 由 alice 创建初始流动性 (USDC/DAI)
    function _addInitialLiquidity(address user, uint256 amountA, uint256 amountB) internal {
        vm.startPrank(user);
        usdc.approve(address(router), type(uint256).max);
        dai.approve(address(router), type(uint256).max);

        router.addLiquidity(
            address(usdc), address(dai),
            amountA, amountB,
            0, 0,
            user,
            block.timestamp + 1000
        );
        vm.stopPrank();
    }
}
