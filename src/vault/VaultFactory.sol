// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "../interfaces/IReyVault.sol";
import "../interfaces/IVeREY.sol";
import "../proxy/UUPSProxy.sol";
import "./BaseVault.sol";

/// @title VaultFactory - 金库工厂
/// @notice 创建和管理不同风险层级的 BaseVault 实例
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 设计:
///   - 为每种 (资产, 层级) 组合部署一个独立金库
///   - 使用 UUPSProxy 部署可升级金库实例
///   - 维护全局金库注册表
///
/// 金库矩阵示例:
///   ┌────────────┬────────────┬──────────────┬─────────────┐
///   │ 资产\层级  │  Stable    │  Growth      │  Aggressive │
///   ├────────────┼────────────┼──────────────┼─────────────┤
///   │ USDC       │ rvUSDC-S   │ rvUSDC-G     │ rvUSDC-A    │
///   │ ETH (WETH) │ rvETH-S    │ rvETH-G      │ rvETH-A     │
///   │ WBTC       │ rvWBTC-S   │ rvWBTC-G     │ rvWBTC-A    │
///   └────────────┴────────────┴──────────────┴─────────────┘
contract VaultFactory is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    // ============ 常量 — veREY 门槛 ============

    /// @notice Growth 层最低 veREY (1,000 veREY)
    uint256 public constant GROWTH_MIN_VEREY = 1_000e18;
    /// @notice Aggressive 层最低 veREY (10,000 veREY)
    uint256 public constant AGGRESSIVE_MIN_VEREY = 10_000e18;

    // ============ 状态变量 ============

    /// @notice BaseVault 实现合约地址 (创建代理时指向)
    address public vaultImplementation;
    /// @notice veREY 合约地址
    address public veREY;
    /// @notice 手续费接收地址 (FeeCollector)
    address public feeReceiver;

    /// @notice 所有已创建的金库地址
    address[] public allVaults;
    /// @notice (资产, 层级) → 金库地址
    mapping(bytes32 => address) public getVault;

    // ============ 事件 ============

    event VaultCreated(
        address indexed vault,
        address indexed asset,
        IReyVault.VaultTier tier,
        string name,
        string symbol
    );
    event VaultImplementationUpdated(address indexed oldImpl, address indexed newImpl);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化工厂
    /// @param _vaultImplementation BaseVault 实现合约
    /// @param _veREY               veREY 合约地址
    /// @param _feeReceiver          手续费接收地址
    /// @param _owner                合约所有者
    function initialize(
        address _vaultImplementation,
        address _veREY,
        address _feeReceiver,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(_vaultImplementation != address(0) && _veREY != address(0) && _feeReceiver != address(0),
                "VaultFactory: ZERO_ADDRESS");

        vaultImplementation = _vaultImplementation;
        veREY = _veREY;
        feeReceiver = _feeReceiver;
    }

    // ============ 金库创建 ============

    /// @notice 创建新金库
    /// @param asset  底层资产地址
    /// @param _tier  金库层级
    /// @param name   vToken 名称
    /// @param symbol vToken 符号
    /// @return vault 新创建的金库地址
    function createVault(
        address asset,
        IReyVault.VaultTier _tier,
        string memory name,
        string memory symbol
    ) external onlyOwner returns (address vault) {
        bytes32 key = _vaultKey(asset, _tier);
        require(getVault[key] == address(0), "VaultFactory: vault already exists");
        require(asset != address(0), "VaultFactory: invalid asset");

        // 根据层级确定 veREY 门槛
        uint256 _minVeREY = _getMinVeREY(_tier);

        // 编码初始化调用
        bytes memory initData = abi.encodeCall(
            BaseVault.initialize,
            (asset, veREY, feeReceiver, _tier, _minVeREY, name, symbol, owner())
        );

        // 使用 UUPSProxy 部署
        UUPSProxy proxy = new UUPSProxy(vaultImplementation, initData);
        vault = address(proxy);

        getVault[key] = vault;
        allVaults.push(vault);

        emit VaultCreated(vault, asset, _tier, name, symbol);
    }

    // ============ 管理 ============

    /// @notice 更新 BaseVault 实现合约 (仅用于新创建的金库)
    /// @dev 已部署金库的升级通过各自的 UUPS 机制
    function setVaultImplementation(address _newImpl) external onlyOwner {
        require(_newImpl != address(0), "VaultFactory: zero address");
        address oldImpl = vaultImplementation;
        vaultImplementation = _newImpl;
        emit VaultImplementationUpdated(oldImpl, _newImpl);
    }

    /// @notice 更新手续费接收地址
    function setFeeReceiver(address _feeReceiver) external onlyOwner {
        require(_feeReceiver != address(0), "VaultFactory: zero address");
        feeReceiver = _feeReceiver;
    }

    // ============ 查询 ============

    /// @notice 获取指定资产+层级的金库地址
    function getVaultByAssetAndTier(address asset, IReyVault.VaultTier _tier) external view returns (address) {
        return getVault[_vaultKey(asset, _tier)];
    }

    /// @notice 获取所有金库数量
    function vaultCount() external view returns (uint256) {
        return allVaults.length;
    }

    /// @notice 获取所有金库地址
    function getAllVaults() external view returns (address[] memory) {
        return allVaults;
    }

    // ============ 内部函数 ============

    /// @dev 生成 (资产, 层级) 的唯一键
    function _vaultKey(address asset, IReyVault.VaultTier _tier) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(asset, uint8(_tier)));
    }

    /// @dev 根据层级返回 veREY 门槛
    function _getMinVeREY(IReyVault.VaultTier _tier) internal pure returns (uint256) {
        if (_tier == IReyVault.VaultTier.Aggressive) return AGGRESSIVE_MIN_VEREY;
        if (_tier == IReyVault.VaultTier.Growth)     return GROWTH_MIN_VEREY;
        return 0; // Stable 无门槛
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
