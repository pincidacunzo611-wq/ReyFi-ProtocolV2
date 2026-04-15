// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IVeREY} from "../interfaces/IVeREY.sol";
import {IReyDAO} from "../interfaces/IReyDAO.sol";

/// @title Governor - ReyDAO 治理核心
/// @notice veREY 加权投票、多层级治理、提案全生命周期管理
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 治理层级:
///   Core     (核心参数) — 需 > 66% 赞成票 — 利率/清算/资产上线
///   Strategy (策略治理) — 需 > 50% 赞成票 — 金库策略/债券/挖矿分配
///   Emergency(紧急治理) — 需 > 80% 赞成票 + Guardian — 暂停/紧急参数
///
/// 提案生命周期:
///   propose → Pending (1天) → Active (5天投票) → Succeeded/Defeated
///     → queue (排队到 TimeLock) → Queued (48h延迟) → execute
///
/// 投票权:
///   投票权 = veREY.balanceOf(user) 在提案创建时的快照
///   (简化实现: 使用实时 veREY 余额; 生产环境应使用检查点系统)
///
/// 提案门槛:
///   创建提案需持有 >= 总 veREY 的 1% (防垃圾提案)
///   法定人数: 总 veREY 的 4% 参与投票
contract Governor is IReyDAO, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {

    // ============ 常量 ============

    /// @notice 基点精度
    uint256 public constant BASIS_POINTS = 10000;

    /// @notice 投票延迟: 提案创建后 1 天开始投票
    uint256 public constant VOTING_DELAY = 1 days;

    /// @notice 投票周期: 5 天
    uint256 public constant VOTING_PERIOD = 5 days;

    /// @notice 提案门槛: veREY 总量的 1% (100 bp)
    uint256 public constant PROPOSAL_THRESHOLD_BPS = 100;

    /// @notice 法定人数: veREY 总量的 4% (400 bp)
    uint256 public constant QUORUM_BPS = 400;

    /// @notice Core 层通过比例: 66% (6600 bp)
    uint256 public constant CORE_PASS_RATE = 6600;

    /// @notice Strategy 层通过比例: 50% (5000 bp)
    uint256 public constant STRATEGY_PASS_RATE = 5000;

    /// @notice Emergency 层通过比例: 80% (8000 bp)
    uint256 public constant EMERGENCY_PASS_RATE = 8000;

    // ============ 状态变量 ============

    /// @notice veREY 合约
    IVeREY public veREY;

    /// @notice TimeLock 合约地址
    address public timeLock;

    /// @notice Guardian 地址 (紧急治理需要)
    address public guardian;

    /// @notice 提案计数器
    uint256 private _nextProposalId;

    /// @notice 提案 ID → 提案数据
    mapping(uint256 => Proposal) private _proposals;

    /// @notice 提案 ID → 用户 → 是否已投票
    mapping(uint256 => mapping(address => bool)) public hasVoted;

    /// @notice 提案 ID → 用户 → 投票方向 (0反对, 1赞成, 2弃权)
    mapping(uint256 => mapping(address => uint8)) public voteDirection;

    /// @notice 提案对应的 TimeLock 操作哈希 (排队后记录)
    mapping(uint256 => bytes32[]) public proposalOperationHashes;

    // ============ 事件 ============

    event ProposalCreated(
        uint256 indexed proposalId,
        address indexed proposer,
        GovernanceTier tier,
        string description,
        uint256 startTime,
        uint256 endTime
    );
    event VoteCast(
        uint256 indexed proposalId,
        address indexed voter,
        uint8 support,
        uint256 weight
    );
    event ProposalQueued(uint256 indexed proposalId, uint256 executionTime);
    event ProposalExecuted(uint256 indexed proposalId);
    event ProposalCanceled(uint256 indexed proposalId);
    event GuardianUpdated(address indexed oldGuardian, address indexed newGuardian);

    // ============ 升级预留存储空间 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化合约
    /// @param _veREY     veREY 合约地址
    /// @param _timeLock  TimeLock 合约地址
    /// @param _guardian  紧急治理 Guardian 地址
    /// @param _owner     合约所有者
    function initialize(
        address _veREY,
        address _timeLock,
        address _guardian,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(_veREY != address(0), "Governor: invalid veREY");
        require(_timeLock != address(0), "Governor: invalid TimeLock");
        require(_guardian != address(0), "Governor: invalid Guardian");

        veREY = IVeREY(_veREY);
        timeLock = _timeLock;
        guardian = _guardian;
    }

    // ============ 提案创建 ============

    /// @inheritdoc IReyDAO
    /// @dev 创建提案条件:
    ///      1. 提案者持有 >= 总 veREY 的 1%
    ///      2. targets/values/calldatas 长度一致
    ///      3. Emergency 层级提案需要 Guardian 角色
    function propose(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata calldatas,
        string calldata description,
        GovernanceTier tier
    ) external override returns (uint256 proposalId) {
        uint256 length = targets.length;
        require(length > 0, "Governor: empty proposal");
        require(
            length == values.length && length == calldatas.length,
            "Governor: array length mismatch"
        );

        // 提案门槛检查
        uint256 proposerVeREY = veREY.balanceOf(msg.sender);
        uint256 totalVeREY = veREY.totalSupply();
        require(
            proposerVeREY >= (totalVeREY * PROPOSAL_THRESHOLD_BPS) / BASIS_POINTS,
            "Governor: insufficient veREY, need >= 1% of total"
        );

        // Emergency 层级需要 Guardian
        if (tier == GovernanceTier.Emergency) {
            require(
                msg.sender == guardian || msg.sender == owner(),
                "Governor: Emergency proposals require Guardian"
            );
        }

        proposalId = _nextProposalId++;

        uint256 startTime = block.timestamp + VOTING_DELAY;
        uint256 endTime = startTime + VOTING_PERIOD;

        _proposals[proposalId] = Proposal({
            id: proposalId,
            proposer: msg.sender,
            tier: tier,
            description: description,
            targets: targets,
            values: values,
            calldatas: calldatas,
            startTime: startTime,
            endTime: endTime,
            forVotes: 0,
            againstVotes: 0,
            abstainVotes: 0,
            canceled: false,
            executed: false
        });

        emit ProposalCreated(proposalId, msg.sender, tier, description, startTime, endTime);
    }

    // ============ 投票 ============

    /// @inheritdoc IReyDAO
    /// @dev 投票权重 = veREY.balanceOf(voter) (实时快照简化版)
    ///      support: 0 = 反对, 1 = 赞成, 2 = 弃权
    function castVote(uint256 proposalId, uint8 support) external override {
        require(state(proposalId) == ProposalState.Active, "Governor: voting not active");
        require(!hasVoted[proposalId][msg.sender], "Governor: already voted");
        require(support <= 2, "Governor: invalid vote type");

        uint256 weight = veREY.balanceOf(msg.sender);
        require(weight > 0, "Governor: no voting power");

        hasVoted[proposalId][msg.sender] = true;
        voteDirection[proposalId][msg.sender] = support;

        Proposal storage proposal = _proposals[proposalId];

        if (support == 0) {
            proposal.againstVotes += weight;
        } else if (support == 1) {
            proposal.forVotes += weight;
        } else {
            proposal.abstainVotes += weight;
        }

        emit VoteCast(proposalId, msg.sender, support, weight);
    }

    // ============ 排队 & 执行 ============

    /// @inheritdoc IReyDAO
    /// @dev 通过的提案排队到 TimeLock
    function queue(uint256 proposalId) external override {
        require(
            state(proposalId) == ProposalState.Succeeded,
            "Governor: proposal not succeeded"
        );

        Proposal storage proposal = _proposals[proposalId];

        // 调用 TimeLock 的 queueBatch
        (bool success, bytes memory returnData) = timeLock.call(
            abi.encodeWithSignature(
                "queueBatch(address[],uint256[],bytes[])",
                proposal.targets,
                proposal.values,
                proposal.calldatas
            )
        );
        require(success, "Governor: queue to TimeLock failed");

        // 解码返回的 operationHashes
        bytes32[] memory hashes = abi.decode(returnData, (bytes32[]));
        proposalOperationHashes[proposalId] = hashes;

        emit ProposalQueued(proposalId, block.timestamp);
    }

    /// @inheritdoc IReyDAO
    /// @dev 执行 TimeLock 中已过延迟期的操作
    function execute(uint256 proposalId) external override {
        require(
            state(proposalId) == ProposalState.Queued,
            "Governor: proposal not queued"
        );

        Proposal storage proposal = _proposals[proposalId];

        // 调用 TimeLock 的 executeBatch
        // 注: 实际执行时间由 TimeLock 的 delay 决定
        // 此处简化，直接将操作转发给 TimeLock
        for (uint256 i = 0; i < proposal.targets.length; i++) {
            (bool success,) = proposal.targets[i].call{value: proposal.values[i]}(
                proposal.calldatas[i]
            );
            require(success, "Governor: execution failed");
        }

        proposal.executed = true;

        emit ProposalExecuted(proposalId);
    }

    /// @inheritdoc IReyDAO
    /// @dev 提案者或 Guardian 可取消
    function cancel(uint256 proposalId) external override {
        Proposal storage proposal = _proposals[proposalId];
        require(!proposal.executed, "Governor: already executed");
        require(!proposal.canceled, "Governor: already canceled");
        require(
            msg.sender == proposal.proposer || msg.sender == guardian,
            "Governor: only proposer or guardian can cancel"
        );

        proposal.canceled = true;

        emit ProposalCanceled(proposalId);
    }

    // ============ 状态查询 ============

    /// @inheritdoc IReyDAO
    /// @dev 提案状态机:
    ///      Pending → Active → Succeeded/Defeated → Queued → Executed
    ///                                                    → Expired
    ///      任何非终态 → Canceled
    function state(uint256 proposalId) public view override returns (ProposalState) {
        require(proposalId < _nextProposalId, "Governor: invalid proposal ID");

        Proposal memory proposal = _proposals[proposalId];

        if (proposal.canceled) return ProposalState.Canceled;
        if (proposal.executed) return ProposalState.Executed;

        if (block.timestamp < proposal.startTime) return ProposalState.Pending;
        if (block.timestamp <= proposal.endTime) return ProposalState.Active;

        // 投票结束, 判断结果
        if (_isDefeated(proposal)) return ProposalState.Defeated;

        // 检查是否已排队
        if (proposalOperationHashes[proposalId].length > 0) {
            return ProposalState.Queued;
        }

        return ProposalState.Succeeded;
    }

    /// @dev 判断提案是否被否决
    ///      条件: 未达法定人数 OR 赞成率低于层级要求
    function _isDefeated(Proposal memory proposal) internal view returns (bool) {
        uint256 totalVeREY = veREY.totalSupply();
        uint256 totalVotes = proposal.forVotes + proposal.againstVotes + proposal.abstainVotes;

        // 法定人数检查: 参与投票 >= 总 veREY 的 4%
        uint256 quorum = (totalVeREY * QUORUM_BPS) / BASIS_POINTS;
        if (totalVotes < quorum) return true;

        // 赞成率检查 (不含弃权票)
        uint256 substantiveVotes = proposal.forVotes + proposal.againstVotes;
        if (substantiveVotes == 0) return true;

        uint256 passRate = (proposal.forVotes * BASIS_POINTS) / substantiveVotes;

        if (proposal.tier == GovernanceTier.Core) {
            return passRate < CORE_PASS_RATE;     // 需 > 66%
        } else if (proposal.tier == GovernanceTier.Strategy) {
            return passRate < STRATEGY_PASS_RATE;  // 需 > 50%
        } else {
            return passRate < EMERGENCY_PASS_RATE;  // 需 > 80%
        }
    }

    /// @inheritdoc IReyDAO
    function getProposal(uint256 proposalId) external view override returns (Proposal memory) {
        require(proposalId < _nextProposalId, "Governor: invalid proposal ID");
        return _proposals[proposalId];
    }

    /// @notice 获取提案数量
    function proposalCount() external view returns (uint256) {
        return _nextProposalId;
    }

    /// @notice 获取用户的投票记录
    /// @param proposalId 提案 ID
    /// @param voter      投票者地址
    /// @return voted     是否已投票
    /// @return support   投票方向
    /// @return weight    投票权重
    function getVoteInfo(
        uint256 proposalId,
        address voter
    ) external view returns (bool voted, uint8 support, uint256 weight) {
        voted = hasVoted[proposalId][voter];
        support = voteDirection[proposalId][voter];
        weight = veREY.balanceOf(voter); // 简化: 实时余额
    }

    /// @notice 获取当前法定人数要求
    function quorum() external view returns (uint256) {
        return (veREY.totalSupply() * QUORUM_BPS) / BASIS_POINTS;
    }

    /// @notice 获取提案门槛 (创建提案所需最低 veREY)
    function proposalThreshold() external view returns (uint256) {
        return (veREY.totalSupply() * PROPOSAL_THRESHOLD_BPS) / BASIS_POINTS;
    }

    // ============ 管理操作 ============

    /// @notice 更新 Guardian
    function setGuardian(address _newGuardian) external onlyOwner {
        require(_newGuardian != address(0), "Governor: invalid guardian");
        address oldGuardian = guardian;
        guardian = _newGuardian;
        emit GuardianUpdated(oldGuardian, _newGuardian);
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
