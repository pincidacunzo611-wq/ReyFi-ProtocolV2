// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Math - 数学工具库
/// @notice 提供 min 和 sqrt 等基础数学函数
library Math {
    /// @notice 返回两个数中较小的一个
    function min(uint256 x, uint256 y) internal pure returns (uint256) {
        return x < y ? x : y;
    }

    /// @notice 牛顿法计算平方根（向下取整）
    /// @dev 用于计算 LP 初始铸造量: sqrt(amount0 * amount1)
    function sqrt(uint256 y) internal pure returns (uint256 z) {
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
