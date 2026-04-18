// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "../interfaces/IVeREY.sol";
import "../interfaces/IRiskEngine.sol";

/// @title LeverageTiers - veREY 杠杆等级管理
/// @notice 根据用户 veREY 持有量确定可用杠杆上限、清算保护和优先权
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 等级体系:
///   ┌────────────────────┬─────────┬──────────┬──────────┬───────────────┐
///   │ 等级               │ veREY   │ 最大杠杆 │ 宽限期   │ 特权          │
///   ├────────────────────┼─────────┼──────────┼──────────┼───────────────┤
///   │ 🥉 Bronze          │ 0       │ 2x       │ 0h       │ 基础杠杆      │
///   │ 🥈 Silver          │ 1,000   │ 5x       │ 1h       │ 中级杠杆      │
///   │ 🥇 Gold            │ 10,000  │ 10x      │ 3h       │ 高级杠杆      │
///   │ 💎 Diamond         │ 100,000 │ 20x      │ 6h       │ 全部特权      │
///   └────────────────────┴─────────┴──────────┴──────────┴───────────────┘
///
/// 💎 Diamond 额外特权:
///   - 清算保护: 6 小时宽限期
///   - 优先清算权: 可优先参与其他用户的头寸清算
///   - 降低清算罚金: 罚金降低 20%
contract LeverageTiers is UUPSUpgradeable, OwnableUpgradeable {
    // ============ 枚举 ============

    enum Tier {
        Bronze, // 0 veREY
        Silver, // 1,000 veREY
        Gold, // 10,000 veREY
        Diamond // 100,000 veREY
    }

    // ============ 数据结构 ============

    /// @notice 等级配置
    struct TierConfig {
        uint256 minVeREY; // 最低 veREY 要求
        uint256 maxLeverage; // 最大杠杆 (1e18 精度, 如 2e18 = 2x)
        uint256 gracePeriod; // 清算宽限期 (秒)
        uint256 penaltyDiscount; // 清算罚金折扣 (基点, 如 2000 = 20% 减免)
        bool hasPriorityLiquidation; // 是否有优先清算权
    }

    // ============ 状态变量 ============

    /// @notice veREY 合约引用
    IVeREY public veREY;

    /// @notice 等级 → 配置
    mapping(Tier => TierConfig) public tierConfigs;

    // ============ 事件 ============

    event TierConfigUpdated(
        Tier indexed tier,
        uint256 maxLeverage,
        uint256 gracePeriod
    );

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化等级配置
    /// @param _veREY veREY 合约地址
    /// @param _owner 合约所有者
    function initialize(address _veREY, address _owner) external initializer {
        __Ownable_init(_owner);

        require(_veREY != address(0), "LeverageTiers: invalid veREY");
        veREY = IVeREY(_veREY);

        // 初始化默认等级配置
        tierConfigs[Tier.Bronze] = TierConfig({
            minVeREY: 0,
            maxLeverage: 2e18, // 2x
            gracePeriod: 0, // 无宽限
            penaltyDiscount: 0, // 无折扣
            hasPriorityLiquidation: false
        });

        tierConfigs[Tier.Silver] = TierConfig({
            minVeREY: 1_000e18,
            maxLeverage: 5e18, // 5x
            gracePeriod: 1 hours,
            penaltyDiscount: 500, // 5% 减免
            hasPriorityLiquidation: false
        });

        tierConfigs[Tier.Gold] = TierConfig({
            minVeREY: 10_000e18,
            maxLeverage: 10e18, // 10x
            gracePeriod: 3 hours,
            penaltyDiscount: 1000, // 10% 减免
            hasPriorityLiquidation: false
        });

        tierConfigs[Tier.Diamond] = TierConfig({
            minVeREY: 100_000e18,
            maxLeverage: 20e18, // 20x
            gracePeriod: 6 hours,
            penaltyDiscount: 2000, // 20% 减免
            hasPriorityLiquidation: true
        });
    }

    // ============ 查询 ============

    /// @notice 获取用户当前等级
    /// @param user 用户地址
    /// @return tier 当前等级
    function getUserTier(address user) public view returns (Tier) {
        uint256 balance = veREY.balanceOf(user);

        if (balance >= tierConfigs[Tier.Diamond].minVeREY) return Tier.Diamond;
        if (balance >= tierConfigs[Tier.Gold].minVeREY) return Tier.Gold;
        if (balance >= tierConfigs[Tier.Silver].minVeREY) return Tier.Silver;
        return Tier.Bronze;
    }

    /// @notice 获取用户的最大杠杆倍数
    /// @param user 用户地址
    /// @return maxLeverage 最大杠杆 (1e18 精度)
    function getMaxLeverage(address user) external view returns (uint256) {
        Tier userTier = getUserTier(user);
        return tierConfigs[userTier].maxLeverage;
    }

    /// @notice 获取用户的清算宽限期
    /// @param user 用户地址
    /// @return gracePeriod 宽限期 (秒)
    function getGracePeriod(address user) external view returns (uint256) {
        Tier userTier = getUserTier(user);
        return tierConfigs[userTier].gracePeriod;
    }

    /// @notice 获取用户的清算罚金折扣
    /// @param user 用户地址
    /// @return discount 折扣 (基点)
    function getPenaltyDiscount(address user) external view returns (uint256) {
        Tier userTier = getUserTier(user);
        return tierConfigs[userTier].penaltyDiscount;
    }

    /// @notice 检查用户是否拥有优先清算权
    /// @param user 用户地址
    /// @return hasPriority 是否有优先权
    function hasPriorityLiquidation(address user) external view returns (bool) {
        Tier userTier = getUserTier(user);
        return tierConfigs[userTier].hasPriorityLiquidation;
    }

    /// @notice 获取完整等级配置
    /// @param _tier 等级
    /// @return config 配置
    function getTierConfig(
        Tier _tier
    ) external view returns (TierConfig memory) {
        return tierConfigs[_tier];
    }

    /// @notice 检查用户是否有权限使用指定杠杆
    /// @param user     用户地址
    /// @param leverage 请求的杠杆 (1e18 精度)
    /// @return allowed 是否允许
    function isLeverageAllowed(
        address user,
        uint256 leverage
    ) external view returns (bool) {
        Tier userTier = getUserTier(user);
        return leverage <= tierConfigs[userTier].maxLeverage;
    }

    // ============ 管理 (DAO 治理) ============

    /// @notice 更新等级配置 (需 DAO 投票 + TimeLock)
    function updateTierConfig(
        Tier _tier,
        uint256 _minVeREY,
        uint256 _maxLeverage,
        uint256 _gracePeriod,
        uint256 _penaltyDiscount,
        bool _hasPriorityLiquidation
    ) external onlyOwner {
        require(
            _maxLeverage >= 1e18 && _maxLeverage <= 50e18,
            "LeverageTiers: leverage out of range"
        );
        require(_penaltyDiscount <= 5000, "LeverageTiers: discount too high");

        tierConfigs[_tier] = TierConfig({
            minVeREY: _minVeREY,
            maxLeverage: _maxLeverage,
            gracePeriod: _gracePeriod,
            penaltyDiscount: _penaltyDiscount,
            hasPriorityLiquidation: _hasPriorityLiquidation
        });

        emit TierConfigUpdated(_tier, _maxLeverage, _gracePeriod);
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
