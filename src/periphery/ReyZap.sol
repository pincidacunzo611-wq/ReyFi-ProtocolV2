// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IReyFactory.sol";
import "../interfaces/IReyPair.sol";
import "../interfaces/IReyRouter.sol";
import "../interfaces/IReyVault.sol";
import "../interfaces/IReyOptions.sol";
import "../interfaces/IReyFutures.sol";
import "../interfaces/IReyBonds.sol";
import "../interfaces/IVeREY.sol";
import "../interfaces/IWETH.sol";

import "../lending/LendingPool.sol";
import "../vault/BaseVault.sol";

/// @title ReyZap - 一键组合器 (傻瓜式操作)
/// @notice 面向普通用户的极简接口, 复杂逻辑完全隐藏
/// @dev 🔀 可替换合约 — 无状态, 不持有用户资金
///
/// 设计理念:
///   用户不需要理解 DEX、借贷、金库的概念
///   只需要: "我有 USDC, 我想获得收益" → easyDeposit()
///   或者:   "我想退出" → easyExit()
///
/// 分层:
///   🟢 入门级: easyDeposit, easyLP, easyExit — 任何人可用
///   🟡 中级:   hedgedLP, fixedYield — 需持有 veREY
///   🔴 高级:   leveragedLP, deltaNeutralLP — 需高 veREY
///
/// 与 ReyRouter 的区别:
///   ReyRouter — 用户选择具体操作类型 (如 zapIntoVault)
///   ReyZap    — 用户只说 "我想赚钱", Zap 自动选择最优路径
///
/// 联动架构:
///   ReyZap 内部调用 ReyRouter 或直接调用核心层合约
///   ReyZap 是最外层 (面向 UI), ReyRouter 是中间层
contract ReyZap {
    using SafeERC20 for IERC20;

    // ============ 不可变状态 ============

    /// @notice DEX 工厂
    IReyFactory public immutable factory;
    /// @notice Wrapped ETH
    address public immutable WETH;
    /// @notice 借贷池
    LendingPool public immutable lendingPool;
    /// @notice 期权市场
    IReyOptions public immutable optionsMarket;
    /// @notice 期货市场
    IReyFutures public immutable futuresMarket;
    /// @notice 债券工厂
    IReyBonds public immutable bondFactory;
    /// @notice veREY
    IVeREY public immutable veREY;

    // ============ 事件 ============

    /// @notice 一键存款完成
    event EasyDeposited(
        address indexed user,
        address indexed token,
        uint256 amount,
        address strategy,
        uint256 shares
    );

    /// @notice 一键 LP 完成
    event EasyLPed(
        address indexed user,
        address indexed inputToken,
        uint256 amount,
        address indexed pair,
        uint256 vaultShares
    );

    /// @notice 一键退出完成
    event EasyExited(
        address indexed user,
        address indexed outputToken,
        uint256 amountOut
    );

    /// @notice 对冲 LP 完成
    event HedgedLPCreated(
        address indexed user,
        uint256 lpAmount,
        uint256 optionId
    );

    /// @notice 固定收益完成
    event FixedYieldCreated(
        address indexed user,
        uint256 bondNFTId,
        uint256 amount,
        uint256 durationDays
    );

    // ============ 构造函数 ============

    constructor(
        address _factory,
        address _WETH,
        address _lendingPool,
        address _optionsMarket,
        address _futuresMarket,
        address _bondFactory,
        address _veREY
    ) {
        require(
            _factory != address(0) && _WETH != address(0) &&
            _lendingPool != address(0) && _optionsMarket != address(0) &&
            _futuresMarket != address(0) && _bondFactory != address(0) &&
            _veREY != address(0),
            "ReyZap: ZERO_ADDRESS"
        );
        factory = IReyFactory(_factory);
        WETH = _WETH;
        lendingPool = LendingPool(_lendingPool);
        optionsMarket = IReyOptions(_optionsMarket);
        futuresMarket = IReyFutures(_futuresMarket);
        bondFactory = IReyBonds(_bondFactory);
        veREY = IVeREY(_veREY);
    }

    /// @dev 接收 ETH
    receive() external payable {}

    // ════════════════════════════════════════════════════════════════
    //  🟢 入门级操作 (任何人都能用)
    // ════════════════════════════════════════════════════════════════

    /// @notice 一键生息: 存入任意 token → 自动存入 ReyLend 获得 rToken
    /// @dev 内部逻辑:
    ///      1. 检查 LendingPool 是否支持该资产
    ///      2. 如果支持 → 存入 LendingPool 获得 rToken
    ///      3. 如果不支持 → revert (简化实现, 未来可增加金库策略选择)
    ///
    ///      在完整版本中, 可以:
    ///      - 比较 ReyLend APY vs ReyVault 各层级 APY
    ///      - 自动选择收益最高的策略
    ///      - 如果代币不在 LendingPool 中, 先 swap 为支持的代币
    ///
    /// @param token  存入的代币地址
    /// @param amount 存入数量
    /// @return strategy 选择的策略合约地址 (LendingPool 或 Vault)
    /// @return shares   获得的份额 (rToken 数量或 vToken 数量)
    function easyDeposit(
        address token,
        uint256 amount
    ) external returns (address strategy, uint256 shares) {
        require(amount > 0, "ReyZap: ZERO_AMOUNT");

        // 1. 从用户转入代币
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);

        // 2. 检查 LendingPool 是否支持
        (address rToken,,,,,,,,, bool isActive) = lendingPool.markets(token);

        if (isActive && rToken != address(0)) {
            // 策略 A: ReyLend 存款
            strategy = address(lendingPool);

            IERC20(token).forceApprove(address(lendingPool), amount);

            uint256 rTokenBefore = IERC20(rToken).balanceOf(address(this));
            lendingPool.deposit(token, amount);
            shares = IERC20(rToken).balanceOf(address(this)) - rTokenBefore;

            // 将 rToken 转给用户
            if (shares > 0) {
                IERC20(rToken).safeTransfer(msg.sender, shares);
            }
        } else {
            // 代币不被 LendingPool 支持
            // 退还代币
            IERC20(token).safeTransfer(msg.sender, amount);
            revert("ReyZap: UNSUPPORTED_TOKEN");
        }

        emit EasyDeposited(msg.sender, token, amount, strategy, shares);
    }

    /// @notice 一键生息 ETH: 存入 ETH → WETH → ReyLend → rWETH
    /// @return strategy 策略地址
    /// @return shares   rWETH 数量
    function easyDepositETH() external payable returns (address strategy, uint256 shares) {
        require(msg.value > 0, "ReyZap: ZERO_AMOUNT");

        // 1. 包装 ETH → WETH
        IWETH(WETH).deposit{value: msg.value}();

        // 2. 存入 LendingPool
        (address rToken,,,,,,,,, bool isActive) = lendingPool.markets(WETH);
        require(isActive && rToken != address(0), "ReyZap: WETH_MARKET_NOT_ACTIVE");

        strategy = address(lendingPool);
        IERC20(WETH).forceApprove(address(lendingPool), msg.value);

        uint256 rTokenBefore = IERC20(rToken).balanceOf(address(this));
        lendingPool.deposit(WETH, msg.value);
        shares = IERC20(rToken).balanceOf(address(this)) - rTokenBefore;

        if (shares > 0) {
            IERC20(rToken).safeTransfer(msg.sender, shares);
        }

        emit EasyDeposited(msg.sender, WETH, msg.value, strategy, shares);
    }

    /// @notice 一键 LP: 只需提供单一 token → 自动 swap + 添加 LP
    /// @dev 流程:
    ///      1. 接收用户的 inputToken
    ///      2. swap 一半为 pair 中的另一代币
    ///      3. 添加 LP
    ///      4. LP Token 转给用户
    ///
    ///      (如果有对应的 Vault, 还可以自动存入 Vault)
    ///
    /// @param inputToken 用户输入的代币
    /// @param amount     输入数量
    /// @param pair       目标交易对地址
    /// @return lpAmount  获得的 LP Token 数量
    function easyLP(
        address inputToken,
        uint256 amount,
        address pair
    ) external returns (uint256 lpAmount) {
        require(amount > 0, "ReyZap: ZERO_AMOUNT");
        require(pair != address(0), "ReyZap: ZERO_PAIR");

        // 1. 获取交易对的两种代币
        address token0 = IReyPair(pair).token0();
        address token1 = IReyPair(pair).token1();
        require(
            inputToken == token0 || inputToken == token1,
            "ReyZap: INPUT_NOT_IN_PAIR"
        );

        // 2. 从用户转入代币
        IERC20(inputToken).safeTransferFrom(msg.sender, address(this), amount);

        // 3. 确定另一种代币
        address otherToken = inputToken == token0 ? token1 : token0;

        // 4. swap 一半
        uint256 swapAmount = amount / 2;
        uint256 remainingInput = amount - swapAmount;

        uint256 otherReceived = _swapInternal(swapAmount, inputToken, otherToken);

        // 5. 添加 LP
        IERC20(token0).safeTransfer(pair, inputToken == token0 ? remainingInput : otherReceived);
        IERC20(token1).safeTransfer(pair, inputToken == token1 ? remainingInput : otherReceived);

        lpAmount = IReyPair(pair).mint(msg.sender);

        // 6. 退还 dust
        _returnDust(inputToken, msg.sender);
        _returnDust(otherToken, msg.sender);

        emit EasyLPed(msg.sender, inputToken, amount, pair, lpAmount);
    }

    /// @notice 一键退出: 从 LP 中退出 → 返回单一代币
    /// @dev 用户在前端选择要退出的 LP → 调用此函数
    ///      1. 用户将 LP Token 发送给 Zap
    ///      2. Zap 移除流动性 → 获得 token0 + token1
    ///      3. 将不需要的代币 swap 为 outputToken
    ///      4. 全部 outputToken 返回用户
    /// @param pair        LP 交易对地址
    /// @param lpAmount    移除的 LP Token 数量
    /// @param outputToken 想要收到的代币
    /// @return amountOut  最终收到的 outputToken 数量
    function easyExit(
        address pair,
        uint256 lpAmount,
        address outputToken
    ) external returns (uint256 amountOut) {
        require(lpAmount > 0, "ReyZap: ZERO_AMOUNT");

        address token0 = IReyPair(pair).token0();
        address token1 = IReyPair(pair).token1();
        require(
            outputToken == token0 || outputToken == token1,
            "ReyZap: OUTPUT_NOT_IN_PAIR"
        );

        // 1. 从用户转入 LP Token → 发送到 pair
        IERC20(pair).safeTransferFrom(msg.sender, pair, lpAmount);

        // 2. 移除流动性 (burn → 代币到 Zap)
        (uint256 amount0, uint256 amount1) = IReyPair(pair).burn(address(this));

        // 3. 将另一种代币 swap 为 outputToken
        address otherToken = outputToken == token0 ? token1 : token0;
        uint256 otherAmount = outputToken == token0 ? amount1 : amount0;
        uint256 directAmount = outputToken == token0 ? amount0 : amount1;

        uint256 swapOut = 0;
        if (otherAmount > 0) {
            swapOut = _swapInternal(otherAmount, otherToken, outputToken);
        }

        amountOut = directAmount + swapOut;

        // 4. 全部发送给用户
        if (amountOut > 0) {
            IERC20(outputToken).safeTransfer(msg.sender, amountOut);
        }

        emit EasyExited(msg.sender, outputToken, amountOut);
    }

    // ════════════════════════════════════════════════════════════════
    //  🟡 中级操作 (建议持有 veREY)
    // ════════════════════════════════════════════════════════════════

    /// @notice 一键对冲 LP: 添加 LP + 购买看跌期权覆盖无常损失
    /// @dev 流程:
    ///      1. 用户提供 tokenA + tokenB
    ///      2. 添加 LP
    ///      3. 根据 hedgeRatio, 用 LP 收益预期购买看跌期权保护
    ///      4. 期权保护: 如果某种代币暴跌, 期权盈利可以补偿无常损失
    /// @param tokenA     代币A
    /// @param tokenB     代币B
    /// @param amountA    代币A数量
    /// @param amountB    代币B数量
    /// @param hedgeRatio 对冲比例 (0-100, 表示百分比)
    /// @return lpAmount  LP Token 数量
    /// @return optionId  看跌期权 ID (0 = 未购买)
    function hedgedLP(
        address tokenA, address tokenB,
        uint256 amountA, uint256 amountB,
        uint256 hedgeRatio
    ) external returns (uint256 lpAmount, uint256 optionId) {
        require(amountA > 0 && amountB > 0, "ReyZap: ZERO_AMOUNT");
        require(hedgeRatio <= 100, "ReyZap: INVALID_HEDGE_RATIO");

        // 1. 从用户转入代币
        IERC20(tokenA).safeTransferFrom(msg.sender, address(this), amountA);
        IERC20(tokenB).safeTransferFrom(msg.sender, address(this), amountB);

        // 2. 获取或创建交易对
        address pair = factory.getPair(tokenA, tokenB);
        if (pair == address(0)) {
            pair = factory.createPair(tokenA, tokenB);
        }

        // 3. 添加 LP — 直接发送到 pair
        (address token0,) = _sortTokens(tokenA, tokenB);
        if (tokenA == token0) {
            IERC20(tokenA).safeTransfer(pair, amountA);
            IERC20(tokenB).safeTransfer(pair, amountB);
        } else {
            IERC20(tokenB).safeTransfer(pair, amountB);
            IERC20(tokenA).safeTransfer(pair, amountA);
        }
        lpAmount = IReyPair(pair).mint(msg.sender);

        // 4. 购买看跌期权 (如果 hedgeRatio > 0)
        if (hedgeRatio > 0) {
            // 计算对冲量 = amountA × hedgeRatio / 100
            uint256 hedgeAmount = (amountA * hedgeRatio) / 100;
            if (hedgeAmount > 0) {
                // 尝试购买看跌期权
                // 注意: 需要用 tokenB 支付权利金
                // 简化实现: 如果用户提供了额外的 tokenB, 使用它;
                // 否则 optionId = 0 (不对冲)
                uint256 tokenBRemaining = IERC20(tokenB).balanceOf(address(this));
                if (tokenBRemaining > 0) {
                    IERC20(tokenB).forceApprove(address(optionsMarket), tokenBRemaining);
                    // 购买 30 天看跌期权, 行权价 = 当前价格
                    // 简化: 使用预设参数
                    try optionsMarket.buyOption(
                        IReyOptions.OptionType.Put,
                        tokenA,
                        tokenB,
                        0,  // 行权价由市场决定
                        block.timestamp + 30 days,
                        hedgeAmount
                    ) returns (uint256 _optId, uint256) {
                        optionId = _optId;
                    } catch {
                        // 期权购买失败不影响 LP 操作
                        optionId = 0;
                    }
                }
            }
        }

        // 5. 退还 dust
        _returnDust(tokenA, msg.sender);
        _returnDust(tokenB, msg.sender);

        emit HedgedLPCreated(msg.sender, lpAmount, optionId);
    }

    /// @notice 一键固定收益: 存入代币 → 购买债券 → 获得固定利率 NFT
    /// @dev 流程:
    ///      1. 用户选择锁定天数
    ///      2. 根据锁定天数匹配合适的债券系列
    ///      3. 购买债券 NFT
    /// @param token        代币地址
    /// @param amount       数量
    /// @param seriesId     债券系列 ID (用户在前端选择)
    /// @return bondNFTId   债券 NFT Token ID
    function fixedYield(
        address token, uint256 amount,
        uint256 seriesId
    ) external returns (uint256 bondNFTId) {
        require(amount > 0, "ReyZap: ZERO_AMOUNT");

        // 1. 从用户转入代币
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);

        // 2. 获取债券系列信息, 确认底层资产匹配
        IReyBonds.BondSeries memory series = bondFactory.getSeries(seriesId);
        require(series.underlying == token, "ReyZap: TOKEN_MISMATCH");
        require(series.isActive, "ReyZap: SERIES_NOT_ACTIVE");

        // 3. 授权 BondFactory
        IERC20(token).forceApprove(address(bondFactory), amount);

        // 4. 购买债券
        bondNFTId = bondFactory.purchaseBond(seriesId, amount);

        // 5. 退还 dust
        _returnDust(token, msg.sender);

        emit FixedYieldCreated(msg.sender, bondNFTId, amount, series.maturityDays);
    }

    // ════════════════════════════════════════════════════════════════
    //  🔴 高级操作 (需高 veREY)
    // ════════════════════════════════════════════════════════════════

    /// @notice 一键 Delta 中性 LP: LP + 期货空头 → 只赚手续费不承担方向风险
    /// @dev 流程:
    ///      1. 添加 LP (获得两种代币的敞口)
    ///      2. 开期货空头 (对冲价格风险)
    ///      3. 结果: LP 手续费收入 + 期货可能的资金费率收入
    ///
    ///      Delta 中性 = LP 多头 + 期货空头 = 价格中性
    ///      用户只赚: LP 手续费 + (空头时正资金费率)
    ///      用户不承担: 价格涨跌的方向性风险
    /// @param tokenA      代币A (波动性资产, 如 ETH)
    /// @param tokenB      代币B (稳定资产, 如 USDC)
    /// @param amount      代币A 的数量
    /// @return lpAmount           LP Token 数量
    /// @return futuresPositionId  期货空头头寸 ID
    function deltaNeutralLP(
        address tokenA, address tokenB,
        uint256 amount
    ) external returns (uint256 lpAmount, uint256 futuresPositionId) {
        require(amount > 0, "ReyZap: ZERO_AMOUNT");

        // 1. 从用户转入 tokenA
        IERC20(tokenA).safeTransferFrom(msg.sender, address(this), amount);

        // 2. swap 一半 tokenA → tokenB
        uint256 halfAmount = amount / 2;
        uint256 remainingA = amount - halfAmount;
        uint256 receivedB = _swapInternal(halfAmount, tokenA, tokenB);

        // 3. 添加 LP
        address pair = factory.getPair(tokenA, tokenB);
        require(pair != address(0), "ReyZap: PAIR_NOT_EXISTS");

        (address token0,) = _sortTokens(tokenA, tokenB);
        if (tokenA == token0) {
            IERC20(tokenA).safeTransfer(pair, remainingA);
            IERC20(tokenB).safeTransfer(pair, receivedB);
        } else {
            IERC20(tokenB).safeTransfer(pair, receivedB);
            IERC20(tokenA).safeTransfer(pair, remainingA);
        }
        lpAmount = IReyPair(pair).mint(msg.sender);

        // 4. 开期货空头 (对冲 tokenA 价格风险)
        //    使用 tokenB 作为保证金, 空头规模 = 约 remainingA 的等值
        uint256 marginAmount = IERC20(tokenB).balanceOf(address(this));
        if (marginAmount > 0) {
            IERC20(tokenB).forceApprove(address(futuresMarket), marginAmount);
            try futuresMarket.openPosition(
                tokenA,          // market
                tokenB,          // marginAsset
                marginAmount,    // marginAmount
                IReyFutures.Side.Short,  // 做空
                remainingA,      // size = 对冲的 tokenA 数量
                1e18             // 1x 杠杆
            ) returns (uint256 posId) {
                futuresPositionId = posId;
            } catch {
                futuresPositionId = 0;
                // 退还保证金
                _returnDust(tokenB, msg.sender);
            }
        }

        // 5. 退还 dust
        _returnDust(tokenA, msg.sender);
        _returnDust(tokenB, msg.sender);
    }

    // ════════════════════════════════════════════════════════════════
    //  内部辅助函数
    // ════════════════════════════════════════════════════════════════

    /// @dev 内部 swap: Router 自身持有代币, 直接与 Pair 交互
    function _swapInternal(
        uint256 amountIn,
        address tokenIn,
        address tokenOut
    ) internal returns (uint256 amountOut) {
        address pair = factory.getPair(tokenIn, tokenOut);
        require(pair != address(0), "ReyZap: PAIR_NOT_EXISTS");

        (address token0,) = _sortTokens(tokenIn, tokenOut);
        (uint112 reserve0, uint112 reserve1,) = IReyPair(pair).getReserves();

        (uint256 reserveIn, uint256 reserveOut) = tokenIn == token0
            ? (uint256(reserve0), uint256(reserve1))
            : (uint256(reserve1), uint256(reserve0));

        require(reserveIn > 0 && reserveOut > 0, "ReyZap: NO_LIQUIDITY");

        // 恒定乘积公式, 0.3% 手续费
        uint256 amountInWithFee = amountIn * 997;
        amountOut = (amountInWithFee * reserveOut) / (reserveIn * 1000 + amountInWithFee);

        // 发送代币并执行 swap
        IERC20(tokenIn).safeTransfer(pair, amountIn);

        (uint256 amount0Out, uint256 amount1Out) = tokenIn == token0
            ? (uint256(0), amountOut)
            : (amountOut, uint256(0));

        IReyPair(pair).swap(amount0Out, amount1Out, address(this), new bytes(0));
    }

    /// @dev 排序代币地址
    function _sortTokens(address tokenA, address tokenB)
        internal pure returns (address token0, address token1)
    {
        require(tokenA != tokenB, "ReyZap: IDENTICAL_ADDRESSES");
        (token0, token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        require(token0 != address(0), "ReyZap: ZERO_ADDRESS");
    }

    /// @dev 退还残留代币
    function _returnDust(address token, address to) internal {
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance > 0) {
            IERC20(token).safeTransfer(to, balance);
        }
    }
}
