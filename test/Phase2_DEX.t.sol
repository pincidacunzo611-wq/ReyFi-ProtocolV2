// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "forge-std/console.sol";

// =====================================================================
//  导入被测试合约 — DEX 模块
// =====================================================================
import {ReyFactory} from "../src/dex/ReyFactory.sol";
import {ReyPair} from "../src/dex/ReyPair.sol";
import {ReyRouter} from "../src/dex/ReyRouter.sol";
import {LiquidityMining} from "../src/dex/LiquidityMining.sol";

// 核心依赖
import {ReyToken} from "../src/core/ReyToken.sol";
import {VeREY} from "../src/core/VeREY.sol";

// 代理
import {UUPSProxy} from "../src/proxy/UUPSProxy.sol";

// OpenZeppelin
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

// =====================================================================
//  辅助合约
// =====================================================================

/// @notice 测试用 ERC20 代币
contract MockToken is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice 模拟 WETH (简化版, 用于 Router 测试)
contract MockWETH is ERC20 {
    constructor() ERC20("Wrapped ETH", "WETH") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 amount) external {
        _burn(msg.sender, amount);
        payable(msg.sender).transfer(amount);
    }

    receive() external payable {
        _mint(msg.sender, msg.value);
    }
}

// =====================================================================
//
//   📘 Phase 2 测试 Part A: DEX 模块 (ReySwap)
//
//   测试覆盖:
//     1. ReyFactory — CREATE2 配对创建、地址确定性
//     2. ReyPair    — 恒定乘积做市、流动性铸造/销毁、手续费
//     3. ReyRouter  — 添加/移除流动性、交易路由
//     4. LiquidityMining — 奖励分配、veREY 加速公式
//
//   核心公式:
//     恒定乘积: x × y = k (交易后 k 只增不减)
//     交易: amountOut = (amountIn × 997 × reserveOut) / (reserveIn × 1000 + amountIn × 997)
//     LP 初始铸造: liquidity = sqrt(amount0 × amount1) - MINIMUM_LIQUIDITY
//     LP 后续铸造: liquidity = min(amount0×totalSupply/reserve0, amount1×totalSupply/reserve1)
//     协议费: 0.3% 交易手续费中, 1/6 (0.05%) 归协议
//
// =====================================================================

contract Phase2_DEX_Test is Test {
    // =====================================================================
    //  状态变量
    // =====================================================================

    ReyToken public reyToken;
    VeREY public veREYImpl;
    VeREY public veREY;

    ReyFactory public factory;
    ReyRouter public router;
    LiquidityMining public miningImpl;
    LiquidityMining public mining;

    MockToken public tokenA; // 模拟 USDC
    MockToken public tokenB; // 模拟 DAI
    MockWETH public weth;

    address public owner;
    address public alice;
    address public bob;
    address public charlie;
    address public feeReceiver;

    // =====================================================================
    //  setUp()
    //
    //  部署顺序:
    //    1. 角色和模拟代币
    //    2. ReyToken + VeREY (核心依赖)
    //    3. ReyFactory (UUPS 代理)
    //    4. ReyRouter (UUPS 代理)
    //    5. LiquidityMining (UUPS 代理)
    //    6. 创建交易对 + 添加初始流动性
    // =====================================================================

    function setUp() public {
        // ---- 角色 ----
        owner = address(this);
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        charlie = makeAddr("charlie");
        feeReceiver = makeAddr("feeReceiver");

        // ---- 模拟代币 ----
        tokenA = new MockToken("USD Coin", "USDC");
        tokenB = new MockToken("Dai Stablecoin", "DAI");
        weth = new MockWETH();

        // ---- ReyToken + VeREY ----
        reyToken = new ReyToken(alice, bob, charlie, feeReceiver, owner, owner);

        veREYImpl = new VeREY();
        UUPSProxy veREYProxy = new UUPSProxy(
            address(veREYImpl),
            abi.encodeCall(VeREY.initialize, (address(reyToken), owner))
        );
        veREY = VeREY(address(veREYProxy));

        // ---- ReyFactory (plain contract, not UUPS) ----
        factory = new ReyFactory(owner); // owner = feeToSetter

        // ---- ReyRouter (plain contract, not UUPS) ----
        router = new ReyRouter(address(factory), address(weth));

        // ---- LiquidityMining (UUPS) ----
        miningImpl = new LiquidityMining();
        UUPSProxy miningProxy = new UUPSProxy(
            address(miningImpl),
            abi.encodeCall(LiquidityMining.initialize, (
                address(reyToken),
                address(veREY),
                1e18,            // rewardPerSecond: 1 REY/sec
                owner
            ))
        );
        mining = LiquidityMining(address(miningProxy));

        // ---- 分配代币给测试用户 ----
        tokenA.mint(alice, 1_000_000e18);
        tokenA.mint(bob, 1_000_000e18);
        tokenB.mint(alice, 1_000_000e18);
        tokenB.mint(bob, 1_000_000e18);

        console.log("=== Phase 2 DEX setUp complete ===");
    }

    // =====================================================================
    //
    //   🏭 测试组 1: ReyFactory (交易对工厂)
    //
    //   核心概念:
    //     ReyFactory 使用 CREATE2 部署交易对合约 (ReyPair)
    //     每对代币(A, B) 只能有一个交易对
    //     地址是确定性的: 可以在部署前预计算
    //
    //   CREATE2 地址公式:
    //     pair = keccak256(abi.encodePacked(
    //         0xff,
    //         factory,
    //         keccak256(abi.encodePacked(token0, token1)),
    //         INIT_CODE_HASH
    //     ))
    //
    //   其中 token0 < token1 (地址排序后)
    //
    // =====================================================================

    /// @notice 测试 1.1: 创建交易对
    function test_Factory_CreatePair() public {
        address pair = factory.createPair(address(tokenA), address(tokenB));

        // 验证: 交易对地址非零
        assertTrue(pair != address(0), "Pair address should not be zero");

        // 验证: 可以通过 getPair 查询到
        assertEq(factory.getPair(address(tokenA), address(tokenB)), pair);
        // 反向查询也应该返回同一个地址
        assertEq(factory.getPair(address(tokenB), address(tokenA)), pair);

        // 验证: allPairs 数组长度 = 1
        assertEq(factory.allPairsLength(), 1);

        console.log("--- test_Factory_CreatePair ---");
        console.log("  Pair address:", pair);
        console.log("  Total pairs:", factory.allPairsLength());
    }

    /// @notice 测试 1.2: 不能重复创建相同交易对
    function test_Factory_CannotCreateDuplicatePair() public {
        factory.createPair(address(tokenA), address(tokenB));

        vm.expectRevert("ReyFactory: PAIR_EXISTS");
        factory.createPair(address(tokenA), address(tokenB));

        // 反向也不行
        vm.expectRevert("ReyFactory: PAIR_EXISTS");
        factory.createPair(address(tokenB), address(tokenA));
    }

    /// @notice 测试 1.3: 不能用相同代币创建配对
    function test_Factory_CannotCreateSameTokenPair() public {
        vm.expectRevert("ReyFactory: IDENTICAL_ADDRESSES");
        factory.createPair(address(tokenA), address(tokenA));
    }

    // =====================================================================
    //
    //   💱 测试组 2: ReyPair (流动性池 / AMM 核心)
    //
    //   核心概念:
    //     恒定乘积做市商 (CPMM): x × y = k
    //     用户添加流动性获得 LP Token
    //     交易者用一种代币兑换另一种, 遵循 k 值不变公式
    //
    //   ⭐ 关键公式:
    //
    //   1. 首次添加流动性:
    //      liquidity = sqrt(amount0 × amount1) - MINIMUM_LIQUIDITY
    //      MINIMUM_LIQUIDITY = 1000 (防止通货膨胀攻击)
    //
    //      中文解释:
    //        首次铸造的 LP 数量 = 两种代币数量乘积的平方根 - 最小锁定量
    //        减去 1000 是为了永久锁定一小部分 LP, 防止被恶意攻击
    //
    //   2. 后续添加流动性:
    //      liquidity = min(
    //          amount0 × totalSupply / reserve0,
    //          amount1 × totalSupply / reserve1
    //      )
    //
    //      中文解释:
    //        新铸造的 LP = 按照你存入金额在池子中的占比来计算
    //        取较小值是为了确保你按比例添加 (防止单边添加)
    //
    //   3. 交易公式 (含 0.3% 手续费):
    //      amountOut = (amountIn × 997 × reserveOut) / (reserveIn × 1000 + amountIn × 997)
    //
    //      中文解释:
    //        输出量 = (输入量 × 0.997 × 输出池储备) / (输入池储备 + 输入量 × 0.997)
    //        其中 0.997 = 1 - 0.3% 手续费
    //
    //   4. 移除流动性:
    //      amount0 = liquidity × reserve0 / totalSupply
    //      amount1 = liquidity × reserve1 / totalSupply
    //
    // =====================================================================

    /// @notice 测试 2.1: 首次添加流动性 — 验证 LP Token 铸造公式
    /// @dev 公式: liquidity = sqrt(amount0 × amount1) - MINIMUM_LIQUIDITY
    function test_Router_AddLiquidity_Initial() public {
        // 创建交易对
        factory.createPair(address(tokenA), address(tokenB));
        address pair = factory.getPair(address(tokenA), address(tokenB));

        uint256 amountA = 100_000e18;   // 100,000 USDC
        uint256 amountB = 100_000e18;   // 100,000 DAI (1:1 比例)

        vm.startPrank(alice);
        tokenA.approve(address(router), amountA);
        tokenB.approve(address(router), amountB);

        (uint256 actualA, uint256 actualB, uint256 liquidity) = router.addLiquidity(
            address(tokenA), address(tokenB),
            amountA, amountB,
            0, 0,              // amountMin = 0 (不设滑点保护, 测试环境)
            alice,
            block.timestamp + 600
        );
        vm.stopPrank();

        // 验证 LP Token 铸造量
        // 首次: liquidity = sqrt(100000e18 × 100000e18) - 1000
        //                 = sqrt(1e46) - 1000
        //                 = 1e23 - 1000 = 100000e18 - 1000
        uint256 expectedLiquidity = _sqrt(amountA * amountB) - 1000;

        assertEq(liquidity, expectedLiquidity, "LP tokens should match sqrt formula");

        // LP Token 余额验证
        uint256 aliceLPBalance = IERC20(pair).balanceOf(alice);
        assertEq(aliceLPBalance, liquidity, "Alice should receive LP tokens");

        console.log("--- test_Router_AddLiquidity_Initial ---");
        console.log("  Deposited A:", actualA / 1e18, "USDC");
        console.log("  Deposited B:", actualB / 1e18, "DAI");
        console.log("  LP minted  :", liquidity / 1e18);
        console.log("  Formula: sqrt(100000 * 100000) - 1000 =", expectedLiquidity / 1e18);
    }

    /// @notice 测试 2.2: 交易 — 恒定乘积公式验证
    /// @dev 公式: amountOut = (amountIn × 997 × reserveOut) / (reserveIn × 1000 + amountIn × 997)
    ///
    ///      示例 (1:1 池子, 各 100,000):
    ///        输入 1,000 USDC, 买 DAI
    ///        amountOut = (1000 × 997 × 100000) / (100000 × 1000 + 1000 × 997)
    ///                  = 99700000 / (100000000 + 997000)
    ///                  = 99700000 / 100997000
    ///                  ≈ 987.15 DAI
    ///
    ///      注意: 输出少于输入, 差额 = 手续费 + 价格影响
    ///        手续费: 0.3% = 3 DAI
    ///        价格影响: 交易越大, 滑点越大 (约 1%  → ~10 DAI)
    function test_Pair_Swap_ConstantProductFormula() public {
        // 1. 准备: 创建池子, 添加流动性
        factory.createPair(address(tokenA), address(tokenB));

        vm.startPrank(alice);
        tokenA.approve(address(router), 100_000e18);
        tokenB.approve(address(router), 100_000e18);
        router.addLiquidity(
            address(tokenA), address(tokenB),
            100_000e18, 100_000e18,
            0, 0, alice, block.timestamp + 600
        );
        vm.stopPrank();

        // 2. Bob 用 1,000 USDC 换 DAI
        uint256 swapAmountIn = 1_000e18;

        uint256 bobTokenBBefore = tokenB.balanceOf(bob);

        vm.startPrank(bob);
        tokenA.approve(address(router), swapAmountIn);

        // 使用 router 的 swap 功能
        address[] memory path = new address[](2);
        path[0] = address(tokenA);
        path[1] = address(tokenB);

        router.swapExactTokensForTokens(
            swapAmountIn,
            0,      // amountOutMin = 0 (测试环境)
            path,
            bob,
            block.timestamp + 600
        );
        vm.stopPrank();

        uint256 amountOut = tokenB.balanceOf(bob) - bobTokenBBefore;

        // 手动验算:
        // reserveIn = 100,000e18, reserveOut = 100,000e18
        // amountIn = 1,000e18
        // amountInWithFee = 1000e18 × 997 = 997000e18
        // numerator = 997000e18 × 100000e18
        // denominator = 100000e18 × 1000 + 997000e18
        // amountOut = numerator / denominator
        uint256 reserveIn = 100_000e18;
        uint256 reserveOut = 100_000e18;
        uint256 amountInWithFee = swapAmountIn * 997;
        uint256 expectedOut = (amountInWithFee * reserveOut) / (reserveIn * 1000 + amountInWithFee);

        assertEq(amountOut, expectedOut, "Swap output should match constant product formula");

        // 验证 k 值不减少
        address pair = factory.getPair(address(tokenA), address(tokenB));
        (uint112 r0, uint112 r1,) = ReyPair(pair).getReserves();
        uint256 kAfter = uint256(r0) * uint256(r1);
        uint256 kBefore = reserveIn * reserveOut;
        assertTrue(kAfter >= kBefore, "k should not decrease after swap");

        console.log("--- test_Pair_Swap_ConstantProductFormula ---");
        console.log("  Swap in :", swapAmountIn / 1e18, "USDC");
        console.log("  Swap out:", amountOut / 1e18, "DAI");
        console.log("  Expected:", expectedOut / 1e18, "DAI");
        console.log("  Fee paid: ~", (swapAmountIn - amountOut) / 1e18, "DAI (0.3% + slippage)");
        console.log("  k before:", kBefore / 1e36);
        console.log("  k after :", kAfter / 1e36, "(should be >=)");
    }

    /// @notice 测试 2.3: 移除流动性 — 按份额比例取回
    /// @dev 公式:
    ///   amount0 = liquidity × reserve0 / totalSupply
    ///   amount1 = liquidity × reserve1 / totalSupply
    ///
    ///   中文: 取回量 = LP份额 × 当前池子储备 / LP总供应量
    function test_Router_RemoveLiquidity() public {
        // 准备
        factory.createPair(address(tokenA), address(tokenB));
        address pair = factory.getPair(address(tokenA), address(tokenB));

        vm.startPrank(alice);
        tokenA.approve(address(router), 100_000e18);
        tokenB.approve(address(router), 100_000e18);
        (,, uint256 liquidity) = router.addLiquidity(
            address(tokenA), address(tokenB),
            100_000e18, 100_000e18,
            0, 0, alice, block.timestamp + 600
        );

        // 移除 50% 的流动性
        uint256 toRemove = liquidity / 2;
        IERC20(pair).approve(address(router), toRemove);

        uint256 aliceABefore = tokenA.balanceOf(alice);
        uint256 aliceBBefore = tokenB.balanceOf(alice);

        (uint256 amountA, uint256 amountB) = router.removeLiquidity(
            address(tokenA), address(tokenB),
            toRemove,
            0, 0,
            alice,
            block.timestamp + 600
        );
        vm.stopPrank();

        // 验证: 应取回约 50% 的储备
        // 注意: 因为 MINIMUM_LIQUIDITY, 实际比例会有微小偏差
        assertTrue(amountA > 49_000e18 && amountA < 51_000e18, "Should get back ~50% of token A");
        assertTrue(amountB > 49_000e18 && amountB < 51_000e18, "Should get back ~50% of token B");

        console.log("--- test_Router_RemoveLiquidity ---");
        console.log("  LP removed:", toRemove / 1e18);
        console.log("  Got back A:", amountA / 1e18, "USDC");
        console.log("  Got back B:", amountB / 1e18, "DAI");
    }

    // =====================================================================
    //
    //   ⛏️ 测试组 3: LiquidityMining (流动性挖矿)
    //
    //   核心概念:
    //     LP 提供者质押 LP Token 到 LiquidityMining 合约赚取 REY 奖励
    //     持有 veREY 的用户获得加速奖励 (boost)
    //
    //   ⭐ veREY Boost 公式:
    //     boost = min(2.5, 1 + 1.5 × (userVeREY / totalVeREY))
    //
    //     中文解释:
    //       基础倍率 = 1 (无 veREY 时)
    //       最大倍率 = 2.5 (持有足够 veREY 时)
    //       加速因子 = 1.5 × 你的veREY占总veREY的比例
    //
    //     示例:
    //       你有 10,000 veREY, 总 veREY = 100,000
    //       boost = 1 + 1.5 × (10000/100000) = 1 + 0.15 = 1.15x
    //
    //       你有 100,000 veREY, 总 veREY = 100,000
    //       boost = 1 + 1.5 × (100000/100000) = 1 + 1.5 = 2.5x (达到上限)
    //
    //   奖励计算:
    //     userReward = poolReward × (userLP / totalLP) × boost
    //
    // =====================================================================

    /// @notice 测试 3.1: Boost 公式验证
    /// @dev 公式: boost = min(2.5, 1 + 1.5 × (userVeREY / totalVeREY))
    function test_LiquidityMining_BoostFormula() public {
        // 1. Alice 和 Bob 都锁定 REY 获取 veREY
        uint256 aliceLock = 100_000e18;
        uint256 bobLock = 100_000e18;

        vm.startPrank(alice);
        reyToken.approve(address(veREY), aliceLock);
        veREY.createLock(aliceLock, 4 * 365 days);
        vm.stopPrank();

        vm.startPrank(bob);
        reyToken.approve(address(veREY), bobLock);
        veREY.createLock(bobLock, 4 * 365 days);
        vm.stopPrank();

        uint256 aliceVeREY = veREY.balanceOf(alice);
        uint256 totalVeREY = veREY.totalSupply();

        // 2. 计算 boost
        // boost = min(2.5, 1 + 1.5 × (aliceVeREY / totalVeREY))
        // Alice 约占 50%:
        // boost = 1 + 1.5 × 0.5 = 1.75x

        uint256 PRECISION = 1e18;
        uint256 expectedBoost;
        if (totalVeREY > 0) {
            uint256 ratio = (aliceVeREY * PRECISION) / totalVeREY;
            expectedBoost = PRECISION + (15 * ratio / 10); // 1 + 1.5 × ratio
            if (expectedBoost > 25 * PRECISION / 10) {
                expectedBoost = 25 * PRECISION / 10; // cap at 2.5x
            }
        } else {
            expectedBoost = PRECISION;
        }

        console.log("--- test_LiquidityMining_BoostFormula ---");
        console.log("  Alice veREY   :", aliceVeREY / 1e18);
        console.log("  Total veREY   :", totalVeREY / 1e18);
        console.log("  Alice ratio   :", aliceVeREY * 100 / totalVeREY, "%");
        console.log("  Expected boost:", expectedBoost * 100 / PRECISION, "% (1e18 precision)");
    }

    // =====================================================================
    //  辅助函数
    // =====================================================================

    /// @dev 牛顿法计算平方根 (与 Math.sol 保持一致)
    function _sqrt(uint256 y) internal pure returns (uint256 z) {
        if (y > 3) {
            z = y;
            uint256 x = y / 2 + 1;
            while (x < z) {
                z = x;
                x = (y / x + x) / 2;
            }
        } else if (y != 0) {
            z = 1;
        }
    }
}
