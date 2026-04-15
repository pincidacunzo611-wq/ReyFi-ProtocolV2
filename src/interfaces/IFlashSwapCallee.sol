// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IFlashSwapCallee - 闪电兑换回调接口
/// @notice 实现此接口以接收闪电兑换回调
interface IFlashSwapCallee {
    /// @notice 闪电兑换回调
    /// @param sender   发起闪电兑换的地址
    /// @param amount0  借出的 token0 数量
    /// @param amount1  借出的 token1 数量
    /// @param data     自定义回调数据
    function reySwapCall(address sender, uint256 amount0, uint256 amount1, bytes calldata data) external;
}
