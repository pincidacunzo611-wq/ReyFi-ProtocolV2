// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IReyDAO - 治理系统接口
/// @notice Governor + GaugeController + BribeMarket 的统一接口
/// @dev veREY 加权投票 + 量表投票 + 贿赂市场
interface IReyDAO {

    // ============ 枚举 ============

    /// @notice 提案状态
    enum ProposalState {
        Pending,     // 已创建, 等待投票开始
        Active,      // 投票进行中
        Canceled,    // 已取消
        Defeated,    // 投票未通过
        Succeeded,   // 投票通过, 等待排队
        Queued,      // 已排队到 TimeLock
        Expired,     // 排队超时未执行
        Executed     // 已执行
    }

    /// @notice 治理层级 (决定投票门槛)
    enum GovernanceTier {
        Core,      // 核心参数 (需 > 66% 票)
        Strategy,  // 策略治理 (需 > 50% 票)
        Emergency  // 紧急治理 (多签 + 80% 票)
    }

    // ============ 结构体 ============

    /// @notice 提案完整信息
    struct Proposal {
        uint256 id;
        address proposer;
        GovernanceTier tier;
        string description;
        address[] targets;
        uint256[] values;
        bytes[] calldatas;
        uint256 startTime;
        uint256 endTime;
        uint256 forVotes;
        uint256 againstVotes;
        uint256 abstainVotes;
        bool canceled;
        bool executed;
    }

    // ============ Governor 操作 ============

    /// @notice 创建提案
    function propose(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata calldatas,
        string calldata description,
        GovernanceTier tier
    ) external returns (uint256 proposalId);

    /// @notice 投票
    /// @param proposalId 提案 ID
    /// @param support    0 = 反对, 1 = 赞成, 2 = 弃权
    function castVote(uint256 proposalId, uint8 support) external;

    /// @notice 将通过的提案排队到 TimeLock
    function queue(uint256 proposalId) external;

    /// @notice 执行 TimeLock 中已过延迟期的提案
    function execute(uint256 proposalId) external;

    /// @notice 取消提案 (提案者或 Guardian)
    function cancel(uint256 proposalId) external;

    // ============ 查询操作 ============

    /// @notice 查询提案状态
    function state(uint256 proposalId) external view returns (ProposalState);

    /// @notice 获取提案信息
    function getProposal(uint256 proposalId) external view returns (Proposal memory);
}
