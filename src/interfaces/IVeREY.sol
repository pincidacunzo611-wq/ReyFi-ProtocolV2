// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IVeREY - 投票托管代币接口
/// @notice 用户锁定 REY 获得 veREY，权重随时间线性衰减
/// @dev veREY 数量 = REY数量 × (锁定剩余天数 / 4年天数)
interface IVeREY {
    /// @notice 锁定余额信息
    /// @param amount 锁定的 REY 数量
    /// @param end    锁定到期时间戳
    struct LockedBalance {
        uint256 amount;
        uint256 end;
    }

    // ============ 写入操作 ============

    /// @notice 创建新的锁定仓位
    /// @param amount       锁定的 REY 数量
    /// @param lockDuration 锁定时长（秒），范围 [7天, 4年]
    function createLock(uint256 amount, uint256 lockDuration) external;

    /// @notice 增加已有锁定仓位的锁定量
    /// @param amount 追加的 REY 数量
    function increaseLockAmount(uint256 amount) external;

    /// @notice 延长锁定时间
    /// @param newLockDuration 新的锁定时长（从当前时间算起）
    function extendLockTime(uint256 newLockDuration) external;

    /// @notice 锁定到期后提取 REY
    function withdraw() external;

    // ============ 查询操作 ============

    /// @notice 获取用户 veREY 余额（含时间衰减）
    /// @param account 用户地址
    /// @return veREY 余额
    function balanceOf(address account) external view returns (uint256);

    /// @notice 获取 veREY 总供应量
    /// @return 总供应量
    function totalSupply() external view returns (uint256);

    /// @notice 获取用户的锁定详情
    /// @param account 用户地址
    /// @return 锁定余额信息
    function locked(address account) external view returns (LockedBalance memory);

    /// @notice 获取用户投票权重（= balanceOf 别名）
    /// @param user 用户地址
    /// @return 投票权重
    function getVotingPower(address user) external view returns (uint256);
}
