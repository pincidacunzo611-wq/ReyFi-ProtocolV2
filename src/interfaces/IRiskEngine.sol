// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IRiskEngine - 风控引擎接口
/// @notice 管理资产风控参数、模块暂停、veREY 杠杆等级
interface IRiskEngine {
    /// @notice 资产风控配置
    /// @param ltv                  贷款价值比（基点，如 7500 = 75%）
    /// @param liquidationThreshold 清算阈值（基点）
    /// @param liquidationPenalty   清算罚金（基点）
    /// @param borrowCap            最大可借数量
    /// @param supplyCap            最大可存数量
    /// @param isActive             资产是否激活
    /// @param isBorrowable         资产是否可借
    /// @param isCollateral         资产是否可作为抵押物
    struct AssetConfig {
        uint256 ltv;
        uint256 liquidationThreshold;
        uint256 liquidationPenalty;
        uint256 borrowCap;
        uint256 supplyCap;
        bool isActive;
        bool isBorrowable;
        bool isCollateral;
    }

    // ============ 查询操作 ============

    /// @notice 获取资产的风控配置
    /// @param asset 资产地址
    /// @return 资产配置
    function getAssetConfig(address asset) external view returns (AssetConfig memory);

    /// @notice 检查模块是否暂停（包括全局暂停）
    /// @param module 模块地址
    /// @return 是否暂停
    function isModulePaused(address module) external view returns (bool);

    /// @notice 检查是否全局暂停
    /// @return 是否全局暂停
    function isGlobalPaused() external view returns (bool);

    /// @notice 根据 veREY 余额获取最大可用杠杆倍数
    /// @dev 0 veREY → 2x, 1000 → 5x, 10000 → 10x, 100000 → 20x
    /// @param veREYBalance 用户 veREY 余额
    /// @return maxLeverage 最大杠杆倍数
    function getLeverageTier(uint256 veREYBalance) external pure returns (uint256 maxLeverage);

    /// @notice 根据 veREY 余额获取清算宽限期
    /// @dev 0 veREY → 0h, 1000 → 1h, 10000 → 3h, 100000 → 6h
    /// @param veREYBalance 用户 veREY 余额
    /// @return gracePeriodSeconds 宽限期（秒）
    function getGracePeriod(uint256 veREYBalance) external pure returns (uint256 gracePeriodSeconds);
}
