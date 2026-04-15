// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IFeeCollector - 手续费收集与分配接口
/// @notice 统一手续费入口，按比例分配给 veREY 持有者、安全基金和协议金库
/// @dev 默认分配: 50% veREY 分红, 10% 安全基金, 40% 协议金库
interface IFeeCollector {
    // ============ 写入操作 ============

    /// @notice 收取手续费（需先 approve）
    /// @param token  手续费代币地址
    /// @param amount 手续费数量
    /// @param source 手续费来源描述（如 "ReySwap", "ReyLend"）
    function collectFee(address token, uint256 amount, string calldata source) external;

    /// @notice 提取用户在某代币上的累积分红
    /// @param token 分红代币地址
    /// @return 实际提取的数量
    function claimDividends(address token) external returns (uint256);

    // ============ 查询操作 ============

    /// @notice 查询用户在某代币上的可提取分红
    /// @param user  用户地址
    /// @param token 分红代币地址
    /// @return 可提取数量
    function getClaimable(address user, address token) external view returns (uint256);
}
