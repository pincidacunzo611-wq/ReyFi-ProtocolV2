// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

import "../interfaces/IRiskEngine.sol";
import "../interfaces/IVeREY.sol";

/// @title RiskEngine - 风控引擎
/// @notice 管理全协议的风控参数、模块暂停机制、veREY 杠杆等级
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 分层风控架构:
///   L1 参数层: LTV/清算阈值/借款上限 等资产级参数管理
///   L2 预言机层: 由 PriceOracle 管理（断路器/心跳）
///   L3 清算层: 由 LiquidationEngine 管理 (Phase 2)
///   L4 紧急层: 本合约管理 — 模块级暂停/全局暂停/Guardian 多签
///   L5 经济层: 安全基金/回购销毁 (Phase 5)
///
/// veREY 杠杆等级:
///   0       veREY → 最多 2x
///   1,000   veREY → 最多 5x
///   10,000  veREY → 最多 10x
///   100,000 veREY → 最多 20x + 清算保护 + 优先清算权
///
/// veREY 清算宽限期:
///   0       veREY → 0 小时
///   1,000   veREY → 1 小时
///   10,000  veREY → 3 小时
///   100,000 veREY → 6 小时
contract RiskEngine is IRiskEngine, UUPSUpgradeable, OwnableUpgradeable, PausableUpgradeable {
    // ============ 常量 — veREY 杠杆等级阈值 ============

    uint256 public constant TIER_1_THRESHOLD = 0;
    uint256 public constant TIER_2_THRESHOLD = 1_000e18;
    uint256 public constant TIER_3_THRESHOLD = 10_000e18;
    uint256 public constant TIER_4_THRESHOLD = 100_000e18;

    uint256 public constant TIER_1_MAX_LEVERAGE = 2;
    uint256 public constant TIER_2_MAX_LEVERAGE = 5;
    uint256 public constant TIER_3_MAX_LEVERAGE = 10;
    uint256 public constant TIER_4_MAX_LEVERAGE = 20;

    // ============ 常量 — 清算宽限期 ============

    uint256 public constant GRACE_PERIOD_NONE = 0;
    uint256 public constant GRACE_PERIOD_MIN  = 1 hours;
    uint256 public constant GRACE_PERIOD_MID  = 3 hours;
    uint256 public constant GRACE_PERIOD_MAX  = 6 hours;

    // ============ 状态变量 ============

    /// @notice veREY 合约引用（查询用户杠杆等级和宽限期）
    IVeREY public veREY;

    /// @notice 紧急操作多签地址（可暂停模块，不可修改参数）
    address public guardian;

    /// @notice 资产风控配置: 资产地址 → AssetConfig
    mapping(address => AssetConfig) public assetConfigs;

    /// @notice 模块暂停状态: 模块地址 → 是否暂停
    mapping(address => bool) public modulePaused;

    /// @notice 所有已注册资产列表
    address[] public registeredAssets;

    /// @notice 所有已注册模块列表
    address[] public registeredModules;

    // ============ 事件 ============

    event AssetConfigSet(
        address indexed asset,
        uint256 ltv,
        uint256 liquidationThreshold,
        uint256 liquidationPenalty,
        uint256 borrowCap,
        uint256 supplyCap
    );
    event AssetDeactivated(address indexed asset);
    event ModuleRegistered(address indexed module);
    event ModulePaused(address indexed module);
    event ModuleUnpaused(address indexed module);
    event GuardianSet(address indexed oldGuardian, address indexed newGuardian);

    // ============ 升级预留存储空间 ============
    uint256[50] private __gap;

    // ============ 修饰符 ============

    /// @notice 仅 Guardian 或 Owner 可调用（用于紧急暂停）
    modifier onlyGuardianOrOwner() {
        require(
            msg.sender == guardian || msg.sender == owner(),
            "RiskEngine: caller is not guardian or owner"
        );
        _;
    }

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化合约
    /// @param _veREY    veREY 合约地址
    /// @param _guardian 紧急操作多签地址（3/5 多签）
    /// @param _owner    合约所有者（后续应转为 TimeLock）
    function initialize(
        address _veREY,
        address _guardian,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);
        __Pausable_init();

        require(_veREY != address(0), "RiskEngine: invalid veREY address");
        require(_guardian != address(0), "RiskEngine: invalid guardian address");

        veREY = IVeREY(_veREY);
        guardian = _guardian;
    }

    // ============ 资产配置管理 ============

    /// @notice 设置/更新资产的风控参数
    /// @param asset                资产地址
    /// @param ltv                  贷款价值比（基点, 如 7500 = 75%）
    /// @param liquidationThreshold 清算阈值（基点, 必须 >= LTV）
    /// @param liquidationPenalty   清算罚金（基点, 最大 2000 = 20%）
    /// @param borrowCap            最大可借数量
    /// @param supplyCap            最大可存数量
    /// @param isBorrowable         是否可借
    /// @param isCollateral         是否可作抵押物
    function setAssetConfig(
        address asset,
        uint256 ltv,
        uint256 liquidationThreshold,
        uint256 liquidationPenalty,
        uint256 borrowCap,
        uint256 supplyCap,
        bool isBorrowable,
        bool isCollateral
    ) external onlyOwner {
        require(asset != address(0), "RiskEngine: invalid asset address");
        require(ltv <= liquidationThreshold, "RiskEngine: LTV must be <= liquidation threshold");
        require(liquidationThreshold <= 9500, "RiskEngine: threshold too high, max 95%");
        require(liquidationPenalty <= 2000, "RiskEngine: penalty too high, max 20%");

        bool isNew = !assetConfigs[asset].isActive;

        assetConfigs[asset] = AssetConfig({
            ltv: ltv,
            liquidationThreshold: liquidationThreshold,
            liquidationPenalty: liquidationPenalty,
            borrowCap: borrowCap,
            supplyCap: supplyCap,
            isActive: true,
            isBorrowable: isBorrowable,
            isCollateral: isCollateral
        });

        if (isNew) {
            registeredAssets.push(asset);
        }

        emit AssetConfigSet(asset, ltv, liquidationThreshold, liquidationPenalty, borrowCap, supplyCap);
    }

    /// @notice 停用资产（不再支持新的借贷/抵押操作）
    /// @param asset 资产地址
    function deactivateAsset(address asset) external onlyOwner {
        require(assetConfigs[asset].isActive, "RiskEngine: asset not active");
        assetConfigs[asset].isActive = false;
        emit AssetDeactivated(asset);
    }

    // ============ 模块管理 ============

    /// @notice 注册协议模块（用于模块级暂停控制）
    /// @param module 模块合约地址
    function registerModule(address module) external onlyOwner {
        require(module != address(0), "RiskEngine: invalid module address");
        registeredModules.push(module);
        emit ModuleRegistered(module);
    }

    /// @notice 暂停单个模块（Guardian 或 Owner 均可）
    /// @param module 模块合约地址
    function pauseModule(address module) external onlyGuardianOrOwner {
        modulePaused[module] = true;
        emit ModulePaused(module);
    }

    /// @notice 恢复单个模块（仅 Owner / TimeLock 可操作）
    /// @param module 模块合约地址
    function unpauseModule(address module) external onlyOwner {
        modulePaused[module] = false;
        emit ModuleUnpaused(module);
    }

    /// @notice 全局暂停 — 冻结所有模块操作（紧急使用）
    function globalPause() external onlyGuardianOrOwner {
        _pause();
    }

    /// @notice 解除全局暂停（仅 Owner / TimeLock 可操作）
    function globalUnpause() external onlyOwner {
        _unpause();
    }

    // ============ Guardian 管理 ============

    /// @notice 更换 Guardian 地址
    /// @param newGuardian 新 Guardian 地址
    function setGuardian(address newGuardian) external onlyOwner {
        require(newGuardian != address(0), "RiskEngine: invalid guardian address");
        address oldGuardian = guardian;
        guardian = newGuardian;
        emit GuardianSet(oldGuardian, newGuardian);
    }

    // ============ 查询操作 ============

    /// @inheritdoc IRiskEngine
    function getAssetConfig(address asset) external view override returns (AssetConfig memory) {
        return assetConfigs[asset];
    }

    /// @inheritdoc IRiskEngine
    /// @dev 模块暂停 = 全局暂停 OR 模块级暂停
    function isModulePaused(address module) external view override returns (bool) {
        return paused() || modulePaused[module];
    }

    /// @inheritdoc IRiskEngine
    function isGlobalPaused() external view override returns (bool) {
        return paused();
    }

    /// @inheritdoc IRiskEngine
    function getLeverageTier(uint256 veREYBalance) external pure override returns (uint256 maxLeverage) {
        if (veREYBalance >= TIER_4_THRESHOLD) {
            return TIER_4_MAX_LEVERAGE; // 20x
        } else if (veREYBalance >= TIER_3_THRESHOLD) {
            return TIER_3_MAX_LEVERAGE; // 10x
        } else if (veREYBalance >= TIER_2_THRESHOLD) {
            return TIER_2_MAX_LEVERAGE; // 5x
        } else {
            return TIER_1_MAX_LEVERAGE; // 2x
        }
    }

    /// @inheritdoc IRiskEngine
    function getGracePeriod(uint256 veREYBalance) external pure override returns (uint256 gracePeriodSeconds) {
        if (veREYBalance >= TIER_4_THRESHOLD) {
            return GRACE_PERIOD_MAX; // 6 hours
        } else if (veREYBalance >= TIER_3_THRESHOLD) {
            return GRACE_PERIOD_MID; // 3 hours
        } else if (veREYBalance >= TIER_2_THRESHOLD) {
            return GRACE_PERIOD_MIN; // 1 hour
        } else {
            return GRACE_PERIOD_NONE; // 0
        }
    }

    /// @notice 获取用户基于 veREY 的最大可用杠杆
    /// @param user 用户地址
    /// @return maxLeverage 最大杠杆倍数
    function getUserMaxLeverage(address user) external view returns (uint256 maxLeverage) {
        uint256 veREYBalance = veREY.balanceOf(user);
        return this.getLeverageTier(veREYBalance);
    }

    /// @notice 获取用户基于 veREY 的清算宽限期
    /// @param user 用户地址
    /// @return gracePeriodSeconds 宽限期（秒）
    function getUserGracePeriod(address user) external view returns (uint256 gracePeriodSeconds) {
        uint256 veREYBalance = veREY.balanceOf(user);
        return this.getGracePeriod(veREYBalance);
    }

    /// @notice 获取所有已注册资产
    function getRegisteredAssets() external view returns (address[] memory) {
        return registeredAssets;
    }

    /// @notice 获取所有已注册模块
    function getRegisteredModules() external view returns (address[] memory) {
        return registeredModules;
    }

    /// @notice 获取已注册资产数量
    function registeredAssetCount() external view returns (uint256) {
        return registeredAssets.length;
    }

    /// @notice 获取已注册模块数量
    function registeredModuleCount() external view returns (uint256) {
        return registeredModules.length;
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
