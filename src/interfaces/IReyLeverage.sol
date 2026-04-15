// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IReyLeverage - 杠杆引擎接口
/// @notice 统一杠杆入口，支持杠杆借贷 / 杠杆 LP / veREY 等级限制
/// @dev Phase 3 实现
interface IReyLeverage {
    // ============ 枚举 ============

    /// @notice 杠杆头寸类型
    enum PositionType {
        LeveragedLending,   // 杠杆借贷 (循环借→存→借, 最大 5x)
        LeveragedLP         // 杠杆 LP  (FlashSwap + LP 抵押, 最大 3x)
    }

    // ============ 数据结构 ============

    /// @notice 杠杆头寸
    struct Position {
        address owner;          // 头寸所有者
        PositionType posType;   // 类型
        address collateral;     // 抵押/底层资产
        address debt;           // 债务资产
        uint256 principal;      // 用户本金
        uint256 leveragedAmount;// 杠杆后总量
        uint256 leverage;       // 杠杆倍数 (1e18 精度, 2e18 = 2x)
        uint256 openTime;       // 建仓时间
        bool isActive;          // 是否活跃
    }

    // ============ 操作 ============

    /// @notice 开立杠杆头寸
    /// @param posType    头寸类型
    /// @param collateral 抵押/底层资产地址
    /// @param debt       债务资产地址
    /// @param amount     用户本金
    /// @param leverage   目标杠杆 (1e18 精度, 如 3e18 = 3x)
    /// @return positionId 新建头寸 ID
    function openPosition(
        PositionType posType,
        address collateral,
        address debt,
        uint256 amount,
        uint256 leverage
    ) external returns (uint256 positionId);

    /// @notice 关闭杠杆头寸
    /// @param positionId 头寸 ID
    /// @return returnAmount 返还给用户的资产数量
    function closePosition(uint256 positionId) external returns (uint256 returnAmount);

    // ============ 查询 ============

    /// @notice 获取头寸信息
    function getPosition(uint256 positionId) external view returns (Position memory);

    /// @notice 获取用户所有头寸 ID
    function getUserPositions(address user) external view returns (uint256[] memory);

    /// @notice 获取用户基于 veREY 的最大杠杆倍数
    function getMaxLeverage(address user) external view returns (uint256);
}
