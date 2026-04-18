// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ILiquidityMining - 流动性挖矿接口
/// @notice GaugeController 通过此接口将投票权重推送到 LiquidityMining 合约
/// @dev 最小接口: 仅包含 GaugeController 需要调用的函数
interface ILiquidityMining {

    /// @notice 挖矿池信息 (简化版, 用于外部查询)
    struct PoolInfo {
        address lpToken;           // LP Token 地址
        uint256 allocPoint;        // 分配权重
        uint256 lastRewardTime;    // 上次奖励结算时间
        uint256 accRewardPerShare; // 每单位质押的累积奖励
        uint256 totalStaked;       // 总质押量
    }

    /// @notice 设置池的分配权重
    /// @param pid         池 ID
    /// @param allocPoint  新的分配权重
    function setPoolAllocPoint(uint256 pid, uint256 allocPoint) external;

    /// @notice 获取池数量
    /// @return 池的总数
    function poolLength() external view returns (uint256);

    /// @notice 获取池信息
    /// @param pid 池 ID
    /// @return lpToken           LP Token 地址
    /// @return allocPoint        分配权重
    /// @return lastRewardTime    上次奖励结算时间
    /// @return accRewardPerShare 每单位质押的累积奖励
    /// @return totalStaked       总质押量
    function poolInfo(uint256 pid) external view returns (
        address lpToken,
        uint256 allocPoint,
        uint256 lastRewardTime,
        uint256 accRewardPerShare,
        uint256 totalStaked
    );
}
