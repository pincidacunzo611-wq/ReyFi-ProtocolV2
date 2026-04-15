// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IReyRouter - 统一操作入口接口
/// @notice 类似 Uniswap Router02, 封装所有多步操作为单笔交易
/// @dev 🔀 可替换合约 — 无状态, 不持有用户资金, 可随时部署新版本
///
/// 外围层 (Periphery) 核心合约, 是用户与协议交互的唯一入口
/// 用户只需 approve ReyRouter 一次, 后续所有操作零额外授权
///
/// 功能分组:
///   1. DEX 操作      — addLiquidity, removeLiquidity, swap 系列
///   2. 借贷操作      — deposit, borrow, repay 系列
///   3. 跨模块组合操作 — zapIntoVault, depositWithProtection, 
///                      openFuturesWithYieldMargin, buyBondAndLock
interface IReyRouter {

    // ============ DEX 操作 (对标 UniswapV2 Router02) ============

    /// @notice 添加流动性
    /// @param tokenA         代币A地址
    /// @param tokenB         代币B地址
    /// @param amountADesired 期望的代币A数量
    /// @param amountBDesired 期望的代币B数量
    /// @param amountAMin     最小代币A数量 (滑点保护)
    /// @param amountBMin     最小代币B数量 (滑点保护)
    /// @param to             LP Token 接收地址
    /// @param deadline       交易截止时间
    /// @return amountA   实际使用的代币A数量
    /// @return amountB   实际使用的代币B数量
    /// @return liquidity 铸造的 LP Token 数量
    function addLiquidity(
        address tokenA, address tokenB,
        uint256 amountADesired, uint256 amountBDesired,
        uint256 amountAMin, uint256 amountBMin,
        address to, uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB, uint256 liquidity);

    /// @notice 添加流动性 (支持原生 ETH)
    function addLiquidityETH(
        address token,
        uint256 amountTokenDesired, uint256 amountTokenMin,
        uint256 amountETHMin,
        address to, uint256 deadline
    ) external payable returns (uint256 amountToken, uint256 amountETH, uint256 liquidity);

    /// @notice 移除流动性
    function removeLiquidity(
        address tokenA, address tokenB,
        uint256 liquidity,
        uint256 amountAMin, uint256 amountBMin,
        address to, uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB);

    /// @notice 移除流动性 (ETH)
    function removeLiquidityETH(
        address token,
        uint256 liquidity,
        uint256 amountTokenMin, uint256 amountETHMin,
        address to, uint256 deadline
    ) external returns (uint256 amountToken, uint256 amountETH);

    /// @notice 精确输入兑换
    function swapExactTokensForTokens(
        uint256 amountIn, uint256 amountOutMin,
        address[] calldata path,
        address to, uint256 deadline
    ) external returns (uint256[] memory amounts);

    /// @notice 精确输出兑换
    function swapTokensForExactTokens(
        uint256 amountOut, uint256 amountInMax,
        address[] calldata path,
        address to, uint256 deadline
    ) external returns (uint256[] memory amounts);

    /// @notice 精确 ETH 输入兑换
    function swapExactETHForTokens(
        uint256 amountOutMin,
        address[] calldata path,
        address to, uint256 deadline
    ) external payable returns (uint256[] memory amounts);

    /// @notice 精确输入兑换为 ETH
    function swapExactTokensForETH(
        uint256 amountIn, uint256 amountOutMin,
        address[] calldata path,
        address to, uint256 deadline
    ) external returns (uint256[] memory amounts);

    // ============ 借贷操作 ============

    /// @notice 一步完成: 存款到 ReyLend + 获得 rToken
    /// @param asset  存入的资产地址
    /// @param amount 存入数量
    function lendDeposit(address asset, uint256 amount) external;

    /// @notice 一步完成: 存款 + 启用为抵押物
    /// @param asset  存入的资产地址
    /// @param amount 存入数量
    function lendDepositAndEnable(address asset, uint256 amount) external;

    /// @notice 一步完成: 存入 ETH → WETH → deposit → rWETH
    function lendDepositETH() external payable;

    /// @notice 一步完成: 借款 (自动检查健康因子)
    /// @param asset  借入的资产地址
    /// @param amount 借入数量
    function lendBorrow(address asset, uint256 amount) external;

    /// @notice 一步完成: 还款 + 取回抵押物
    /// @param debtAsset      偿还的资产地址
    /// @param repayAmount    偿还数量
    /// @param collateral     取回的抵押物资产地址
    /// @param withdrawAmount 取回的 rToken 数量
    function lendRepayAndWithdraw(
        address debtAsset, uint256 repayAmount,
        address collateral, uint256 withdrawAmount
    ) external;

    // ============ 跨模块组合操作 (核心价值) ============

    /// @notice 一步完成: 单币 → swap一半 → 添加LP → LP存入金库
    /// @dev 用户只需持有单一 token, Router 自动:
    ///      1. 一半 swap 为另一 token (由 tokenA/tokenB 确定交易对)
    ///      2. 添加 LP
    ///      3. LP 存入金库
    /// @param inputToken  用户输入的 token (必须是 tokenA 或 tokenB 之一)
    /// @param amount      输入数量
    /// @param tokenA      LP 交易对 token A
    /// @param tokenB      LP 交易对 token B
    /// @param vaultAddress 金库地址
    /// @param minLPOut    最小 LP 输出量 (滑点保护)
    /// @param deadline    交易截止时间
    /// @return vaultShares 获得的金库份额
    function zapIntoVault(
        address inputToken,
        uint256 amount,
        address tokenA,
        address tokenB,
        address vaultAddress,
        uint256 minLPOut,
        uint256 deadline
    ) external returns (uint256 vaultShares);

    /// @notice 一步完成: 存款 → 借贷 → 购买看跌期权保护
    /// @param collateral     抵押资产地址
    /// @param depositAmount  存款数量
    /// @param borrowAsset    借入的资产地址
    /// @param borrowAmount   借入数量
    /// @param putStrikePrice 看跌期权行权价 (8位精度)
    /// @param putExpiry      看跌期权到期时间戳
    function depositWithProtection(
        address collateral, uint256 depositAmount,
        address borrowAsset, uint256 borrowAmount,
        uint256 putStrikePrice, uint256 putExpiry
    ) external;

    /// @notice 一步完成: 存入资产 → 转为 rToken (生息保证金) → 开期货仓位
    /// @param marginAsset  保证金资产地址
    /// @param marginAmount 保证金数量
    /// @param market       期货市场标的资产地址
    /// @param isLong       是否做多
    /// @param leverage     杠杆倍数 (1e18 精度)
    /// @return positionId  期货头寸 ID
    function openFuturesWithYieldMargin(
        address marginAsset, uint256 marginAmount,
        address market, bool isLong, uint256 leverage
    ) external returns (uint256 positionId);

    /// @notice 一步完成: 购买债券 → (如果是协议债券, 将获得的 REY) → 锁定为 veREY
    /// @param seriesId    债券系列 ID
    /// @param amount      购买本金
    /// @param lockDuration veREY 锁定时长 (秒), 0 表示不锁定
    /// @return bondId     债券 NFT tokenId
    function buyBondAndLock(
        uint256 seriesId, uint256 amount,
        uint256 lockDuration
    ) external returns (uint256 bondId);

    // ============ 价格查询 ============

    /// @notice 计算给定输入量的输出量
    function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)
        external pure returns (uint256 amountOut);

    /// @notice 计算给定输出量所需的输入量
    function getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut)
        external pure returns (uint256 amountIn);

    /// @notice 沿路径计算每一跳的输出量
    function getAmountsOut(uint256 amountIn, address[] calldata path)
        external view returns (uint256[] memory amounts);

    /// @notice 沿路径反向计算每一跳的输入量
    function getAmountsIn(uint256 amountOut, address[] calldata path)
        external view returns (uint256[] memory amounts);
}
