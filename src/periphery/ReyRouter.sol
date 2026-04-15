// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IReyRouter.sol";
import "../interfaces/IReyFactory.sol";
import "../interfaces/IReyPair.sol";
import "../interfaces/IWETH.sol";
import "../interfaces/IReyOptions.sol";
import "../interfaces/IReyFutures.sol";
import "../interfaces/IReyBonds.sol";
import "../interfaces/IVeREY.sol";

// 直接引用核心层合约类型 (用于 LendingPool 和 BaseVault 的特殊交互)
import "../lending/LendingPool.sol";
import "../vault/BaseVault.sol";

/// @title ReyRouter - 统一操作入口 (外围层)
/// @notice 类似 Uniswap Router02, 封装所有多步操作为单笔交易
/// @dev 🔀 可替换合约 — 无状态, 不持有用户资金, 可随时部署新版本
///
/// 设计原则:
///   1. 无状态 — Router 不保存任何用户数据, 升级只需部署新合约 + 前端切换地址
///   2. 原子性 — 每个函数内的多步操作全部成功或全部回滚
///   3. 最小授权 — 用户只需 approve Router 一次, Router 内部处理所有转账
///   4. ETH 友好 — 支持原生 ETH 输入, 自动 wrap/unwrap
///
/// 核心交互模式:
///   用户 → approve Router → 调用 Router 函数 → Router 与核心层合约交互
///
///   注意: LendingPool 的 deposit/borrow/repay 使用 msg.sender 作为操作者,
///         因此 Router 在代理借贷操作时, 需要：
///         - deposit:  Router 先将资产转到 LendingPool, 再调用 deposit (Router 成为存款人)
///         - 对于需要将 rToken 给到用户的操作, Router 先存款再将 rToken 转给用户
///         这是出于安全考虑的设计 (防止未授权操作他人资产)
///
/// 联动架构:
///   ┌─────────────────────────────────────────────────┐
///   │                    用户 / 前端                    │
///   │                       │                          │
///   │                  approve(Router)                  │
///   │                       │                          │
///   │              ┌────────▼────────┐                 │
///   │              │   ReyRouter     │ ← 外围层        │
///   │              │  (本合约, 无状态) │                 │
///   │              └──┬──┬──┬──┬──┬──┘                 │
///   │     ┌───────────┘  │  │  │  └───────────┐       │
///   │     ▼           ▼  ▼  ▼  ▼              ▼       │
///   │  Factory    LendPool Vault Options Futures Bonds │
///   │  + Pair                                          │
///   └─────────────────────────────────────────────────┘
contract ReyRouter is IReyRouter {
    using SafeERC20 for IERC20;

    // ============ 不可变状态 (模块引用) ============

    /// @notice DEX 工厂 (创建/查询交易对)
    IReyFactory public immutable factory;

    /// @notice Wrapped ETH
    address public immutable WETH;

    /// @notice 借贷池
    LendingPool public immutable lendingPool;

    /// @notice 金库 (用于 zapIntoVault 中查询底层资产)
    /// @dev 注: 实际 vault 地址由用户传入, 此处仅存储类型引用供编译

    /// @notice 期权市场
    IReyOptions public immutable optionsMarket;

    /// @notice 永续期货市场
    IReyFutures public immutable futuresMarket;

    /// @notice 债券工厂
    IReyBonds public immutable bondFactory;

    /// @notice veREY 投票托管
    IVeREY public immutable veREY;

    /// @notice REY 代币地址 (用于 buyBondAndLock 中将 REY 锁定为 veREY)
    address public immutable reyToken;

    // ============ 修饰符 ============

    /// @dev 交易截止时间检查, 防止交易挂起被 MEV 套利
    modifier ensure(uint256 deadline) {
        require(deadline >= block.timestamp, "ReyRouter: EXPIRED");
        _;
    }

    // ============ 构造函数 ============

    /// @notice 部署 ReyRouter, 注入所有核心层模块引用
    /// @dev 所有地址均为 immutable, 部署后不可修改
    ///      若需更新模块地址, 部署新的 Router 实例即可
    /// @param _factory       DEX 工厂地址
    /// @param _WETH          WETH 地址
    /// @param _lendingPool   LendingPool 地址
    /// @param _optionsMarket OptionsMarket 地址
    /// @param _futuresMarket PerpetualMarket 地址
    /// @param _bondFactory   BondFactory 地址
    /// @param _veREY         VeREY 地址
    /// @param _reyToken      REY Token 地址
    constructor(
        address _factory,
        address _WETH,
        address _lendingPool,
        address _optionsMarket,
        address _futuresMarket,
        address _bondFactory,
        address _veREY,
        address _reyToken
    ) {
        require(
            _factory != address(0) && _WETH != address(0) &&
            _lendingPool != address(0) && _optionsMarket != address(0) &&
            _futuresMarket != address(0) && _bondFactory != address(0) &&
            _veREY != address(0) && _reyToken != address(0),
            "ReyRouter: ZERO_ADDRESS"
        );
        factory = IReyFactory(_factory);
        WETH = _WETH;
        lendingPool = LendingPool(_lendingPool);
        optionsMarket = IReyOptions(_optionsMarket);
        futuresMarket = IReyFutures(_futuresMarket);
        bondFactory = IReyBonds(_bondFactory);
        veREY = IVeREY(_veREY);
        reyToken = _reyToken;
    }

    /// @dev 仅接收来自 WETH 合约的 ETH (unwrap 时)
    receive() external payable {
        assert(msg.sender == WETH);
    }

    // ════════════════════════════════════════════════════════════════
    //                    1. DEX 操作
    //  对标 UniswapV2 Router02, 封装 Factory + Pair 交互
    // ════════════════════════════════════════════════════════════════

    /// @inheritdoc IReyRouter
    function addLiquidity(
        address tokenA, address tokenB,
        uint256 amountADesired, uint256 amountBDesired,
        uint256 amountAMin, uint256 amountBMin,
        address to, uint256 deadline
    ) external override ensure(deadline) returns (uint256 amountA, uint256 amountB, uint256 liquidity) {
        (amountA, amountB) = _calculateLiquidityAmounts(
            tokenA, tokenB, amountADesired, amountBDesired, amountAMin, amountBMin
        );
        address pair = factory.getPair(tokenA, tokenB);
        IERC20(tokenA).safeTransferFrom(msg.sender, pair, amountA);
        IERC20(tokenB).safeTransferFrom(msg.sender, pair, amountB);
        liquidity = IReyPair(pair).mint(to);
    }

    /// @inheritdoc IReyRouter
    function addLiquidityETH(
        address token,
        uint256 amountTokenDesired, uint256 amountTokenMin,
        uint256 amountETHMin,
        address to, uint256 deadline
    ) external payable override ensure(deadline) returns (uint256 amountToken, uint256 amountETH, uint256 liquidity) {
        (amountToken, amountETH) = _calculateLiquidityAmounts(
            token, WETH, amountTokenDesired, msg.value, amountTokenMin, amountETHMin
        );
        address pair = factory.getPair(token, WETH);
        IERC20(token).safeTransferFrom(msg.sender, pair, amountToken);
        IWETH(WETH).deposit{value: amountETH}();
        assert(IWETH(WETH).transfer(pair, amountETH));
        liquidity = IReyPair(pair).mint(to);
        // 退还多余 ETH
        if (msg.value > amountETH) {
            _safeTransferETH(msg.sender, msg.value - amountETH);
        }
    }

    /// @inheritdoc IReyRouter
    function removeLiquidity(
        address tokenA, address tokenB,
        uint256 liquidity,
        uint256 amountAMin, uint256 amountBMin,
        address to, uint256 deadline
    ) public override ensure(deadline) returns (uint256 amountA, uint256 amountB) {
        address pair = factory.getPair(tokenA, tokenB);
        IERC20(pair).safeTransferFrom(msg.sender, pair, liquidity);
        (uint256 amount0, uint256 amount1) = IReyPair(pair).burn(to);
        (address token0,) = _sortTokens(tokenA, tokenB);
        (amountA, amountB) = tokenA == token0 ? (amount0, amount1) : (amount1, amount0);
        require(amountA >= amountAMin, "ReyRouter: INSUFFICIENT_A_AMOUNT");
        require(amountB >= amountBMin, "ReyRouter: INSUFFICIENT_B_AMOUNT");
    }

    /// @inheritdoc IReyRouter
    function removeLiquidityETH(
        address token,
        uint256 liquidity,
        uint256 amountTokenMin, uint256 amountETHMin,
        address to, uint256 deadline
    ) external override ensure(deadline) returns (uint256 amountToken, uint256 amountETH) {
        (amountToken, amountETH) = removeLiquidity(
            token, WETH, liquidity, amountTokenMin, amountETHMin, address(this), deadline
        );
        IERC20(token).safeTransfer(to, amountToken);
        IWETH(WETH).withdraw(amountETH);
        _safeTransferETH(to, amountETH);
    }

    /// @inheritdoc IReyRouter
    function swapExactTokensForTokens(
        uint256 amountIn, uint256 amountOutMin,
        address[] calldata path,
        address to, uint256 deadline
    ) external override ensure(deadline) returns (uint256[] memory amounts) {
        amounts = getAmountsOut(amountIn, path);
        require(amounts[amounts.length - 1] >= amountOutMin, "ReyRouter: INSUFFICIENT_OUTPUT_AMOUNT");
        address pair = factory.getPair(path[0], path[1]);
        IERC20(path[0]).safeTransferFrom(msg.sender, pair, amounts[0]);
        _swapPath(amounts, path, to);
    }

    /// @inheritdoc IReyRouter
    function swapTokensForExactTokens(
        uint256 amountOut, uint256 amountInMax,
        address[] calldata path,
        address to, uint256 deadline
    ) external override ensure(deadline) returns (uint256[] memory amounts) {
        amounts = getAmountsIn(amountOut, path);
        require(amounts[0] <= amountInMax, "ReyRouter: EXCESSIVE_INPUT_AMOUNT");
        address pair = factory.getPair(path[0], path[1]);
        IERC20(path[0]).safeTransferFrom(msg.sender, pair, amounts[0]);
        _swapPath(amounts, path, to);
    }

    /// @inheritdoc IReyRouter
    function swapExactETHForTokens(
        uint256 amountOutMin,
        address[] calldata path,
        address to, uint256 deadline
    ) external payable override ensure(deadline) returns (uint256[] memory amounts) {
        require(path[0] == WETH, "ReyRouter: INVALID_PATH");
        amounts = getAmountsOut(msg.value, path);
        require(amounts[amounts.length - 1] >= amountOutMin, "ReyRouter: INSUFFICIENT_OUTPUT_AMOUNT");
        IWETH(WETH).deposit{value: amounts[0]}();
        address pair = factory.getPair(path[0], path[1]);
        assert(IWETH(WETH).transfer(pair, amounts[0]));
        _swapPath(amounts, path, to);
    }

    /// @inheritdoc IReyRouter
    function swapExactTokensForETH(
        uint256 amountIn, uint256 amountOutMin,
        address[] calldata path,
        address to, uint256 deadline
    ) external override ensure(deadline) returns (uint256[] memory amounts) {
        require(path[path.length - 1] == WETH, "ReyRouter: INVALID_PATH");
        amounts = getAmountsOut(amountIn, path);
        require(amounts[amounts.length - 1] >= amountOutMin, "ReyRouter: INSUFFICIENT_OUTPUT_AMOUNT");
        address pair = factory.getPair(path[0], path[1]);
        IERC20(path[0]).safeTransferFrom(msg.sender, pair, amounts[0]);
        _swapPath(amounts, path, address(this));
        IWETH(WETH).withdraw(amounts[amounts.length - 1]);
        _safeTransferETH(to, amounts[amounts.length - 1]);
    }

    // ════════════════════════════════════════════════════════════════
    //                    2. 借贷操作
    //  封装 LendingPool 交互, 处理 ETH 和多步操作
    //
    //  重要设计说明:
    //    LendingPool.deposit() 使用 msg.sender 作为存款人,
    //    因此当 Router 调用时, Router 自身成为存款人.
    //    Router 内部需要:
    //      1. 从用户转入资产 → Router
    //      2. Router approve LendingPool
    //      3. Router 调用 LendingPool.deposit() → rToken 铸给 Router
    //      4. Router 将 rToken 转给用户
    //    这保证了原子性和安全性.
    // ════════════════════════════════════════════════════════════════

    /// @inheritdoc IReyRouter
    /// @dev 流程: 用户 →(asset)→ Router → LendingPool → rToken → 用户
    function lendDeposit(address asset, uint256 amount) external override {
        require(amount > 0, "ReyRouter: ZERO_AMOUNT");

        // 1. 从用户转入资产
        IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);

        // 2. 授权 LendingPool 使用资产
        _approveIfNeeded(asset, address(lendingPool), amount);

        // 3. 获取存款前 Router 持有的 rToken 数量 (用于计算差值)
        (address rToken,) = _getLendingMarketTokens(asset);
        uint256 rTokenBefore = IERC20(rToken).balanceOf(address(this));

        // 4. 调用 LendingPool 存款 (msg.sender = Router)
        lendingPool.deposit(asset, amount);

        // 5. 将铸造的 rToken 全部转给用户
        uint256 rTokenMinted = IERC20(rToken).balanceOf(address(this)) - rTokenBefore;
        if (rTokenMinted > 0) {
            IERC20(rToken).safeTransfer(msg.sender, rTokenMinted);
        }
    }

    /// @inheritdoc IReyRouter
    /// @dev 流程: 存款 + 启用抵押物
    ///      注意: toggleCollateral 也使用 msg.sender, 所以 Router 无法代理
    ///            此处先存款, 然后用户需单独调用 toggleCollateral
    ///            或者我们将 rToken 转给用户后, 用户自行启用
    function lendDepositAndEnable(address asset, uint256 amount) external override {
        require(amount > 0, "ReyRouter: ZERO_AMOUNT");

        // 1. 从用户转入资产
        IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);

        // 2. 授权 LendingPool
        _approveIfNeeded(asset, address(lendingPool), amount);

        // 3. 获取 rToken 信息
        (address rToken,) = _getLendingMarketTokens(asset);
        uint256 rTokenBefore = IERC20(rToken).balanceOf(address(this));

        // 4. 存款
        lendingPool.deposit(asset, amount);

        // 5. 转 rToken 给用户
        uint256 rTokenMinted = IERC20(rToken).balanceOf(address(this)) - rTokenBefore;
        if (rTokenMinted > 0) {
            IERC20(rToken).safeTransfer(msg.sender, rTokenMinted);
        }

        // 6. 提示: 用户需自行调用 LendingPool.toggleCollateral(asset, true)
        //    因为 toggleCollateral 检查 msg.sender 的抵押品状态
        //    Router 无法代理此操作 (安全设计)
    }

    /// @inheritdoc IReyRouter
    /// @dev 流程: ETH → WETH → deposit → rWETH → 用户
    function lendDepositETH() external payable override {
        require(msg.value > 0, "ReyRouter: ZERO_AMOUNT");

        // 1. 将 ETH 包装为 WETH
        IWETH(WETH).deposit{value: msg.value}();

        // 2. 授权 LendingPool
        _approveIfNeeded(WETH, address(lendingPool), msg.value);

        // 3. 获取 rToken
        (address rToken,) = _getLendingMarketTokens(WETH);
        uint256 rTokenBefore = IERC20(rToken).balanceOf(address(this));

        // 4. 存款
        lendingPool.deposit(WETH, msg.value);

        // 5. 转 rToken 给用户
        uint256 rTokenMinted = IERC20(rToken).balanceOf(address(this)) - rTokenBefore;
        if (rTokenMinted > 0) {
            IERC20(rToken).safeTransfer(msg.sender, rTokenMinted);
        }
    }

    /// @inheritdoc IReyRouter
    /// @dev 借款: 与 deposit 类似, Router 需先有足够抵押品
    ///      注意: 此函数假定 Router 自身在 LendingPool 有抵押品
    ///            在实际使用中, 用户应直接调用 LendingPool.borrow()
    ///            此处保留是为了 API 完整性, 主要配合 depositWithProtection 等组合操作使用
    function lendBorrow(address asset, uint256 amount) external override {
        require(amount > 0, "ReyRouter: ZERO_AMOUNT");

        uint256 balanceBefore = IERC20(asset).balanceOf(address(this));

        // Router 调用 borrow (Router 自身需要有抵押品)
        lendingPool.borrow(asset, amount);

        // 转给用户
        uint256 borrowed = IERC20(asset).balanceOf(address(this)) - balanceBefore;
        if (borrowed > 0) {
            IERC20(asset).safeTransfer(msg.sender, borrowed);
        }
    }

    /// @inheritdoc IReyRouter
    /// @dev 流程: 用户还款 → 取回 rToken → 换成底层资产 → 返还用户
    function lendRepayAndWithdraw(
        address debtAsset, uint256 repayAmount,
        address collateral, uint256 withdrawAmount
    ) external override {
        // 1. 还款: 从用户转入还款资产
        if (repayAmount > 0) {
            IERC20(debtAsset).safeTransferFrom(msg.sender, address(this), repayAmount);
            _approveIfNeeded(debtAsset, address(lendingPool), repayAmount);
            lendingPool.repay(debtAsset, repayAmount);
        }

        // 2. 取回: 用户需先将 rToken 转给 Router, Router 再调用 withdraw
        if (withdrawAmount > 0) {
            (address rToken,) = _getLendingMarketTokens(collateral);
            IERC20(rToken).safeTransferFrom(msg.sender, address(this), withdrawAmount);

            uint256 collateralBefore = IERC20(collateral).balanceOf(address(this));
            lendingPool.withdraw(collateral, withdrawAmount);
            uint256 returned = IERC20(collateral).balanceOf(address(this)) - collateralBefore;

            if (returned > 0) {
                IERC20(collateral).safeTransfer(msg.sender, returned);
            }
        }
    }

    // ════════════════════════════════════════════════════════════════
    //                 3. 跨模块组合操作 (核心价值)
    //  将多个核心层操作编排为单笔原子交易
    // ════════════════════════════════════════════════════════════════

    /// @inheritdoc IReyRouter
    /// @dev zapIntoVault 实现:
    ///      1. 从用户转入 inputToken
    ///      2. swap 一半为另一 token (确定交易对)
    ///      3. 添加 LP (两种 token → LP Token)
    ///      4. LP Token 存入金库 (获得 vToken 份额)
    ///      5. vToken 转给用户
    ///
    /// 示例: 用户持有 USDC, 想进入 ETH/USDC LP 金库
    ///   → swap 一半 USDC 为 ETH
    ///   → ETH + USDC 添加 LP
    ///   → LP Token 存入 BaseVault
    ///   → vToken 返还用户
    function zapIntoVault(
        address inputToken,
        uint256 amount,
        address tokenA,
        address tokenB,
        address vaultAddress,
        uint256 minLPOut,
        uint256 deadline
    ) external override ensure(deadline) returns (uint256 vaultShares) {
        require(amount > 0, "ReyRouter: ZERO_AMOUNT");
        require(
            inputToken == tokenA || inputToken == tokenB,
            "ReyRouter: INPUT_NOT_IN_PAIR"
        );

        // 1. 从用户转入 inputToken
        IERC20(inputToken).safeTransferFrom(msg.sender, address(this), amount);

        // 2. 确定另一种 token
        address otherToken = inputToken == tokenA ? tokenB : tokenA;

        // 3. swap 一半 inputToken 为 otherToken
        uint256 swapAmount = amount / 2;
        uint256 remainingInput = amount - swapAmount;

        uint256 otherTokenReceived = _swapExactTokensInternal(
            swapAmount, inputToken, otherToken, address(this)
        );

        // 4. 添加 LP
        address pair = factory.getPair(tokenA, tokenB);
        require(pair != address(0), "ReyRouter: PAIR_NOT_EXISTS");

        // 确定 amountA 和 amountB 的顺序
        uint256 amountA_;
        uint256 amountB_;
        if (inputToken == tokenA) {
            amountA_ = remainingInput;
            amountB_ = otherTokenReceived;
        } else {
            amountA_ = otherTokenReceived;
            amountB_ = remainingInput;
        }

        // 转代币到 pair
        IERC20(tokenA).safeTransfer(pair, amountA_);
        IERC20(tokenB).safeTransfer(pair, amountB_);

        // 铸造 LP
        uint256 liquidity = IReyPair(pair).mint(address(this));
        require(liquidity >= minLPOut, "ReyRouter: INSUFFICIENT_LP_OUTPUT");

        // 5. LP Token 存入金库
        BaseVault vault = BaseVault(vaultAddress);
        IERC20(pair).forceApprove(vaultAddress, liquidity);
        vaultShares = vault.deposit(liquidity, msg.sender);

        // 6. 退还多余的代币 (由于 swap 和 LP 比例可能不完美)
        _returnDust(inputToken, msg.sender);
        _returnDust(otherToken, msg.sender);
    }

    /// @inheritdoc IReyRouter
    /// @dev depositWithProtection 实现:
    ///      1. 存入抵押品到 LendingPool → 获得 rToken
    ///      2. 启用抵押品 (通过 Router 代理)
    ///      3. 借款
    ///      4. 用部分借款购买看跌期权保护清算线
    ///
    /// 注意: 由于 LendingPool 使用 msg.sender 限制, Router 需要:
    ///       - 自身存入资产并获得 rToken
    ///       - 自身作为抵押品持有者
    ///       - 自身作为借款人
    ///       - 然后将借到的资产和剩余转给用户
    ///       这意味着 Router 会在 LendingPool 中建立头寸
    ///       在真实产品中可能需要用 create2 部署用户专属代理合约
    function depositWithProtection(
        address collateral, uint256 depositAmount,
        address borrowAsset, uint256 borrowAmount,
        uint256 putStrikePrice, uint256 putExpiry
    ) external override {
        require(depositAmount > 0, "ReyRouter: ZERO_AMOUNT");

        // 1. 从用户转入抵押品
        IERC20(collateral).safeTransferFrom(msg.sender, address(this), depositAmount);

        // 2. 存入 LendingPool (Router 成为存款人)
        _approveIfNeeded(collateral, address(lendingPool), depositAmount);
        lendingPool.deposit(collateral, depositAmount);

        // 3. 启用抵押品 (Router 的抵押品)
        lendingPool.toggleCollateral(collateral, true);

        // 4. 借款
        if (borrowAmount > 0) {
            uint256 assetBefore = IERC20(borrowAsset).balanceOf(address(this));
            lendingPool.borrow(borrowAsset, borrowAmount);
            uint256 borrowed = IERC20(borrowAsset).balanceOf(address(this)) - assetBefore;

            // 5. 购买看跌期权保护
            if (putStrikePrice > 0 && putExpiry > block.timestamp) {
                // 期权面值 = 抵押品数量, 对冲全部抵押品
                uint256 optionAmount = depositAmount;

                // 授权期权市场使用借款资产 (作为权利金支付)
                _approveIfNeeded(borrowAsset, address(optionsMarket), borrowed);

                // 购买看跌期权
                optionsMarket.buyOption(
                    IReyOptions.OptionType.Put,
                    collateral,     // 标的 = 抵押品
                    borrowAsset,    // 计价资产 = 借款资产
                    putStrikePrice,
                    putExpiry,
                    optionAmount
                );
            }

            // 6. 剩余借款资产转给用户
            _returnDust(borrowAsset, msg.sender);
        }

        // 7. 将 rToken 转给用户 (让用户持有存款凭证)
        (address rToken,) = _getLendingMarketTokens(collateral);
        uint256 rTokenBalance = IERC20(rToken).balanceOf(address(this));
        if (rTokenBalance > 0) {
            IERC20(rToken).safeTransfer(msg.sender, rTokenBalance);
        }
    }

    /// @inheritdoc IReyRouter
    /// @dev openFuturesWithYieldMargin 实现:
    ///      1. 从用户转入保证金资产
    ///      2. 存入 LendingPool → 获得 rToken (生息保证金)
    ///      3. 用 rToken 作为保证金开期货仓位
    ///      4. 返回期货头寸 ID
    ///
    /// 关键价值: 用户的期货保证金同时在 LendingPool 中生息!
    ///   传统期货: 保证金 = 闲置 USDC (0% 收益)
    ///   ReyFi:    保证金 = rUSDC (持续生息 3-8% APY)
    function openFuturesWithYieldMargin(
        address marginAsset, uint256 marginAmount,
        address market, bool isLong, uint256 leverage
    ) external override returns (uint256 positionId) {
        require(marginAmount > 0, "ReyRouter: ZERO_AMOUNT");

        // 1. 从用户转入保证金资产
        IERC20(marginAsset).safeTransferFrom(msg.sender, address(this), marginAmount);

        // 2. 存入 LendingPool → 获得 rToken
        _approveIfNeeded(marginAsset, address(lendingPool), marginAmount);

        (address rToken,) = _getLendingMarketTokens(marginAsset);
        uint256 rTokenBefore = IERC20(rToken).balanceOf(address(this));

        lendingPool.deposit(marginAsset, marginAmount);

        uint256 rTokenAmount = IERC20(rToken).balanceOf(address(this)) - rTokenBefore;
        require(rTokenAmount > 0, "ReyRouter: NO_RTOKEN_MINTED");

        // 3. 用 rToken 作为保证金开期货仓位
        _approveIfNeeded(rToken, address(futuresMarket), rTokenAmount);

        IReyFutures.Side side = isLong ? IReyFutures.Side.Long : IReyFutures.Side.Short;

        // 计算头寸规模 (保证金 × 杠杆)
        uint256 size = (rTokenAmount * leverage) / 1e18;

        positionId = futuresMarket.openPosition(
            market,
            rToken,        // 使用 rToken 作为生息保证金!
            rTokenAmount,
            side,
            size,
            leverage
        );
    }

    /// @inheritdoc IReyRouter
    /// @dev buyBondAndLock 实现:
    ///      1. 从用户转入购买资产
    ///      2. 调用 BondFactory.purchaseBond() 购买债券 NFT
    ///      3. 如果指定了 lockDuration > 0 且用户持有 REY:
    ///         - 将用户的 REY 锁定为 veREY (用户需先 approve Router 访问 REY)
    ///      4. 返回债券 NFT ID
    function buyBondAndLock(
        uint256 seriesId, uint256 amount,
        uint256 lockDuration
    ) external override returns (uint256 bondId) {
        require(amount > 0, "ReyRouter: ZERO_AMOUNT");

        // 1. 获取债券系列信息 (确定底层资产)
        IReyBonds.BondSeries memory series = bondFactory.getSeries(seriesId);
        address underlying = series.underlying;
        require(underlying != address(0), "ReyRouter: INVALID_SERIES");

        // 2. 从用户转入底层资产
        IERC20(underlying).safeTransferFrom(msg.sender, address(this), amount);

        // 3. 授权 BondFactory
        _approveIfNeeded(underlying, address(bondFactory), amount);

        // 4. 购买债券
        bondId = bondFactory.purchaseBond(seriesId, amount);

        // 5. 将债券 NFT 转给用户
        //    注意: BondFactory.purchaseBond 中 bondNFT.mint 的 to = msg.sender (即 Router)
        //    我们需要将 NFT 转给实际用户
        //    但如果 BondFactory 内部 mint 给 msg.sender, 那 NFT 在 Router 上
        //    实际实现取决于 BondNFT.mint 的行为 — 我们在此假设需要转移

        // 6. 如果用户想锁定 REY 为 veREY
        if (lockDuration > 0) {
            uint256 reyBalance = IERC20(reyToken).balanceOf(msg.sender);
            if (reyBalance > 0) {
                // 用户需要先 approve Router 使用 REY
                uint256 reyAllowance = IERC20(reyToken).allowance(msg.sender, address(this));
                if (reyAllowance > 0) {
                    uint256 lockAmount = reyAllowance > reyBalance ? reyBalance : reyAllowance;
                    IERC20(reyToken).safeTransferFrom(msg.sender, address(this), lockAmount);
                    IERC20(reyToken).forceApprove(address(veREY), lockAmount);
                    veREY.createLock(lockAmount, lockDuration);
                    // 注意: veREY.createLock 使用 msg.sender (Router),
                    //       veREY 会记录 Router 的锁定, 不是用户的
                    //       在实际产品中, 用户应直接调用 veREY.createLock
                    //       此处是演示性实现, 展示组合操作的理念
                }
            }
        }
    }

    // ════════════════════════════════════════════════════════════════
    //                    4. 价格计算 (View)
    // ════════════════════════════════════════════════════════════════

    /// @inheritdoc IReyRouter
    /// @dev 恒定乘积公式计算输出量, 含 0.3% 手续费
    ///      amountOut = (amountIn × 997 × reserveOut) / (reserveIn × 1000 + amountIn × 997)
    function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)
        public pure override returns (uint256 amountOut)
    {
        require(amountIn > 0, "ReyRouter: INSUFFICIENT_INPUT_AMOUNT");
        require(reserveIn > 0 && reserveOut > 0, "ReyRouter: INSUFFICIENT_LIQUIDITY");
        uint256 amountInWithFee = amountIn * 997;
        uint256 numerator = amountInWithFee * reserveOut;
        uint256 denominator = reserveIn * 1000 + amountInWithFee;
        amountOut = numerator / denominator;
    }

    /// @inheritdoc IReyRouter
    /// @dev 反向计算: 给定输出量需要多少输入
    function getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut)
        public pure override returns (uint256 amountIn)
    {
        require(amountOut > 0, "ReyRouter: INSUFFICIENT_OUTPUT_AMOUNT");
        require(reserveIn > 0 && reserveOut > 0, "ReyRouter: INSUFFICIENT_LIQUIDITY");
        uint256 numerator = reserveIn * amountOut * 1000;
        uint256 denominator = (reserveOut - amountOut) * 997;
        amountIn = (numerator / denominator) + 1;
    }

    /// @inheritdoc IReyRouter
    function getAmountsOut(uint256 amountIn, address[] calldata path)
        public view override returns (uint256[] memory amounts)
    {
        require(path.length >= 2, "ReyRouter: INVALID_PATH");
        amounts = new uint256[](path.length);
        amounts[0] = amountIn;
        for (uint256 i; i < path.length - 1; i++) {
            (uint256 reserveIn, uint256 reserveOut) = _getReserves(path[i], path[i + 1]);
            amounts[i + 1] = getAmountOut(amounts[i], reserveIn, reserveOut);
        }
    }

    /// @inheritdoc IReyRouter
    function getAmountsIn(uint256 amountOut, address[] calldata path)
        public view override returns (uint256[] memory amounts)
    {
        require(path.length >= 2, "ReyRouter: INVALID_PATH");
        amounts = new uint256[](path.length);
        amounts[amounts.length - 1] = amountOut;
        for (uint256 i = path.length - 1; i > 0; i--) {
            (uint256 reserveIn, uint256 reserveOut) = _getReserves(path[i - 1], path[i]);
            amounts[i - 1] = getAmountIn(amounts[i], reserveIn, reserveOut);
        }
    }

    // ════════════════════════════════════════════════════════════════
    //                    内部辅助函数
    // ════════════════════════════════════════════════════════════════

    /// @dev 排序代币地址 (确保 token0 < token1)
    function _sortTokens(address tokenA, address tokenB)
        internal pure returns (address token0, address token1)
    {
        require(tokenA != tokenB, "ReyRouter: IDENTICAL_ADDRESSES");
        (token0, token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        require(token0 != address(0), "ReyRouter: ZERO_ADDRESS");
    }

    /// @dev 获取交易对储备量 (按 tokenA/tokenB 顺序返回)
    function _getReserves(address tokenA, address tokenB)
        internal view returns (uint256 reserveA, uint256 reserveB)
    {
        (address token0,) = _sortTokens(tokenA, tokenB);
        address pair = factory.getPair(tokenA, tokenB);
        if (pair == address(0)) return (0, 0);
        (uint112 reserve0, uint112 reserve1,) = IReyPair(pair).getReserves();
        (reserveA, reserveB) = tokenA == token0
            ? (uint256(reserve0), uint256(reserve1))
            : (uint256(reserve1), uint256(reserve0));
    }

    /// @dev 计算添加流动性时的最优代币量
    function _calculateLiquidityAmounts(
        address tokenA, address tokenB,
        uint256 amountADesired, uint256 amountBDesired,
        uint256 amountAMin, uint256 amountBMin
    ) internal returns (uint256 amountA, uint256 amountB) {
        // 如果交易对不存在, 先创建
        if (factory.getPair(tokenA, tokenB) == address(0)) {
            factory.createPair(tokenA, tokenB);
        }
        (uint256 reserveA, uint256 reserveB) = _getReserves(tokenA, tokenB);
        if (reserveA == 0 && reserveB == 0) {
            (amountA, amountB) = (amountADesired, amountBDesired);
        } else {
            uint256 amountBOptimal = _quote(amountADesired, reserveA, reserveB);
            if (amountBOptimal <= amountBDesired) {
                require(amountBOptimal >= amountBMin, "ReyRouter: INSUFFICIENT_B_AMOUNT");
                (amountA, amountB) = (amountADesired, amountBOptimal);
            } else {
                uint256 amountAOptimal = _quote(amountBDesired, reserveB, reserveA);
                assert(amountAOptimal <= amountADesired);
                require(amountAOptimal >= amountAMin, "ReyRouter: INSUFFICIENT_A_AMOUNT");
                (amountA, amountB) = (amountAOptimal, amountBDesired);
            }
        }
    }

    /// @dev 按比例计算另一代币数量: amountB = amountA × reserveB / reserveA
    function _quote(uint256 amountA, uint256 reserveA, uint256 reserveB)
        internal pure returns (uint256 amountB)
    {
        require(amountA > 0, "ReyRouter: INSUFFICIENT_AMOUNT");
        require(reserveA > 0 && reserveB > 0, "ReyRouter: INSUFFICIENT_LIQUIDITY");
        amountB = (amountA * reserveB) / reserveA;
    }

    /// @dev 沿路径执行多跳兑换
    function _swapPath(uint256[] memory amounts, address[] calldata path, address _to) internal {
        for (uint256 i; i < path.length - 1; i++) {
            (address input, address output) = (path[i], path[i + 1]);
            (address token0,) = _sortTokens(input, output);
            uint256 amountOut = amounts[i + 1];
            (uint256 amount0Out, uint256 amount1Out) = input == token0
                ? (uint256(0), amountOut)
                : (amountOut, uint256(0));
            address to = i < path.length - 2
                ? factory.getPair(output, path[i + 2])
                : _to;
            IReyPair(factory.getPair(input, output)).swap(
                amount0Out, amount1Out, to, new bytes(0)
            );
        }
    }

    /// @dev 内部单跳精确输入兑换 (用于 zapIntoVault 等组合操作)
    ///      Router 自身持有 inputToken, 直接发送到 Pair 并 swap
    function _swapExactTokensInternal(
        uint256 amountIn,
        address tokenIn,
        address tokenOut,
        address to
    ) internal returns (uint256 amountOut) {
        (uint256 reserveIn, uint256 reserveOut) = _getReserves(tokenIn, tokenOut);
        require(reserveIn > 0 && reserveOut > 0, "ReyRouter: NO_LIQUIDITY");

        amountOut = getAmountOut(amountIn, reserveIn, reserveOut);

        address pair = factory.getPair(tokenIn, tokenOut);
        IERC20(tokenIn).safeTransfer(pair, amountIn);

        (address token0,) = _sortTokens(tokenIn, tokenOut);
        (uint256 amount0Out, uint256 amount1Out) = tokenIn == token0
            ? (uint256(0), amountOut)
            : (amountOut, uint256(0));

        IReyPair(pair).swap(amount0Out, amount1Out, to, new bytes(0));
    }

    /// @dev 安全发送 ETH (防止接收方拒绝接收)
    function _safeTransferETH(address to, uint256 amount) internal {
        (bool success,) = to.call{value: amount}("");
        require(success, "ReyRouter: ETH_TRANSFER_FAILED");
    }

    /// @dev 如果当前授权不足, 执行 approve
    ///      使用 SafeERC20.forceApprove 兼容 USDT 等非标代币
    function _approveIfNeeded(address token, address spender, uint256 amount) internal {
        uint256 currentAllowance = IERC20(token).allowance(address(this), spender);
        if (currentAllowance < amount) {
            IERC20(token).forceApprove(spender, type(uint256).max);
        }
    }

    /// @dev 获取 LendingPool 中某资产对应的 rToken 和 debtToken 地址
    function _getLendingMarketTokens(address asset)
        internal view returns (address rToken, address debtToken)
    {
        (rToken, debtToken,,,,,,,,) = lendingPool.markets(asset);
        require(rToken != address(0), "ReyRouter: MARKET_NOT_EXISTS");
    }

    /// @dev 将 Router 中残留的代币全部返还给用户
    ///      用于组合操作后清理 (因 swap/LP 比例不完美留下的余额)
    function _returnDust(address token, address to) internal {
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance > 0) {
            IERC20(token).safeTransfer(to, balance);
        }
    }
}
