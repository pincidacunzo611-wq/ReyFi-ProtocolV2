// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @title UUPSProxy - UUPS 代理合约
/// @notice 所有可升级合约的代理容器，基于 ERC-1967 标准
/// @dev 升级逻辑在实现合约中（UUPS 模式），而非代理合约中
///
/// 部署方式:
///   1. 部署实现合约（如 LendingPool）
///   2. 部署 UUPSProxy(实现地址, initialize 编码数据)
///   3. 用户通过代理地址交互
///
/// 升级方式:
///   1. 部署新实现合约
///   2. 通过代理调用 upgradeToAndCall(新实现, 迁移数据)
///   3. 升级权限由实现合约的 _authorizeUpgrade 控制
contract UUPSProxy is ERC1967Proxy {
    /// @notice 部署代理合约
    /// @param implementation 初始实现合约地址
    /// @param data           初始化调用数据（通常是 abi.encodeCall(impl.initialize, (...))）
    constructor(
        address implementation,
        bytes memory data
    ) ERC1967Proxy(implementation, data) {}
}
