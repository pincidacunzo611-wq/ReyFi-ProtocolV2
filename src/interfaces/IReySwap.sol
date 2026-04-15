// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IReySwap - AMM DEX 接口（Phase 2 预定义）
/// @notice ReySwap 是 UniswapV2 风格的恒定乘积做市商
/// @dev Phase 2 实现，此处仅定义接口供其他模块引用
interface IReySwap {
    // ============ 查询操作 ============

    /// @notice 获取交易对的储备量
    /// @param tokenA 代币A地址
    /// @param tokenB 代币B地址
    /// @return reserveA 代币A储备量
    /// @return reserveB 代币B储备量
    function getReserves(
        address tokenA,
        address tokenB
    ) external view returns (uint256 reserveA, uint256 reserveB);

    // ============ 交易操作 ============

    /// @notice 精确输入兑换
    /// @param tokenIn      输入代币地址
    /// @param tokenOut     输出代币地址
    /// @param amountIn     输入数量
    /// @param amountOutMin 最小输出数量（滑点保护）
    /// @param to           接收地址
    /// @return amountOut   实际输出数量
    function swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOutMin,
        address to
    ) external returns (uint256 amountOut);

    // ============ 流动性操作 ============

    /// @notice 添加流动性
    function addLiquidity(
        address tokenA,
        address tokenB,
        uint256 amountADesired,
        uint256 amountBDesired,
        uint256 amountAMin,
        uint256 amountBMin,
        address to,
        uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB, uint256 liquidity);

    /// @notice 移除流动性
    function removeLiquidity(
        address tokenA,
        address tokenB,
        uint256 liquidity,
        uint256 amountAMin,
        uint256 amountBMin,
        address to,
        uint256 deadline
    ) external returns (uint256 amountA, uint256 amountB);

    /// @notice 获取交易对地址
    function getPair(address tokenA, address tokenB) external view returns (address pair);
}
