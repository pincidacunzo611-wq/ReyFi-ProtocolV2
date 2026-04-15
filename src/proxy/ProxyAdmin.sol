// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";

/// @title ProxyAdmin - 代理管理合约
/// @notice 统一管理所有已部署代理合约的注册表，便于追踪和批量操作
/// @dev owner 应设为 TimeLock 合约地址（Phase 5 部署后切换）
///
/// 设计说明:
///   在 UUPS 模式下，升级权限在实现合约中控制，ProxyAdmin 不直接参与升级。
///   本合约是一个注册表 + 管理工具，用于:
///   - 追踪所有已部署的代理和实现合约
///   - 提供统一的查询接口
///   - 记录升级历史
contract ProxyAdmin is Ownable {
    // ============ 数据结构 ============

    /// @notice 代理部署信息
    /// @param proxy          代理合约地址
    /// @param implementation 当前实现合约地址
    /// @param deployedAt     部署时间戳
    struct ProxyInfo {
        address proxy;
        address implementation;
        uint256 deployedAt;
    }

    // ============ 状态变量 ============

    /// @notice 通过名称查询代理信息（如 "LendingPool", "VeREY"）
    mapping(string => ProxyInfo) public proxies;

    /// @notice 所有已注册的代理名称
    string[] public proxyNames;

    /// @notice 代理地址 → 名称的反向映射
    mapping(address => string) public proxyToName;

    // ============ 事件 ============

    event ProxyRegistered(string indexed name, address proxy, address implementation);
    event ImplementationUpdated(string indexed name, address oldImpl, address newImpl);

    // ============ 构造函数 ============

    /// @notice 部署 ProxyAdmin
    /// @param _owner 管理员地址（后续应转为 TimeLock）
    constructor(address _owner) Ownable(_owner) {}

    // ============ 注册操作 ============

    /// @notice 注册已部署的代理合约
    /// @param name           代理名称标识（如 "VeREY", "LendingPool"）
    /// @param proxy          代理合约地址
    /// @param implementation 当前实现合约地址
    function registerProxy(
        string calldata name,
        address proxy,
        address implementation
    ) external onlyOwner {
        require(proxy != address(0), "ProxyAdmin: invalid proxy");
        require(implementation != address(0), "ProxyAdmin: invalid implementation");
        require(proxies[name].proxy == address(0), "ProxyAdmin: name already registered");

        proxies[name] = ProxyInfo({
            proxy: proxy,
            implementation: implementation,
            deployedAt: block.timestamp
        });

        proxyNames.push(name);
        proxyToName[proxy] = name;

        emit ProxyRegistered(name, proxy, implementation);
    }

    /// @notice 更新代理的实现地址记录（在 UUPS 升级后调用以保持同步）
    /// @param name              代理名称标识
    /// @param newImplementation 新实现合约地址
    function updateImplementation(
        string calldata name,
        address newImplementation
    ) external onlyOwner {
        require(proxies[name].proxy != address(0), "ProxyAdmin: proxy not registered");
        require(newImplementation != address(0), "ProxyAdmin: invalid implementation");

        address oldImpl = proxies[name].implementation;
        proxies[name].implementation = newImplementation;

        emit ImplementationUpdated(name, oldImpl, newImplementation);
    }

    // ============ 查询操作 ============

    /// @notice 获取代理合约地址
    /// @param name 代理名称标识
    /// @return 代理合约地址
    function getProxy(string calldata name) external view returns (address) {
        return proxies[name].proxy;
    }

    /// @notice 获取当前实现合约地址
    /// @param name 代理名称标识
    /// @return 实现合约地址
    function getImplementation(string calldata name) external view returns (address) {
        return proxies[name].implementation;
    }

    /// @notice 获取所有已注册代理的数量
    /// @return 代理数量
    function getProxyCount() external view returns (uint256) {
        return proxyNames.length;
    }

    /// @notice 获取所有已注册代理名称
    /// @return 名称数组
    function getAllProxyNames() external view returns (string[] memory) {
        return proxyNames;
    }
}
