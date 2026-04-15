// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title UQ112x112 - 112.112 定点数库
/// @notice 用于 TWAP 价格累加器的定点数运算
/// @dev UniswapV2 使用 UQ112.112 格式存储价格累加值
///      - 112 位整数部分 + 112 位小数部分 = 224 位
///      - 可以安全地存储在 uint224 中
///      - 乘法结果用 uint256 存储防止溢出
library UQ112x112 {
    uint224 constant Q112 = 2 ** 112;

    /// @notice 将 uint112 编码为 UQ112x112 定点数
    function encode(uint112 y) internal pure returns (uint224 z) {
        z = uint224(y) * Q112;
    }

    /// @notice UQ112x112 除以 uint112，结果仍为 UQ112x112
    function uqdiv(uint224 x, uint112 y) internal pure returns (uint224 z) {
        z = x / uint224(y);
    }
}
