// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title TimeLock - 时间锁合约
/// @notice 所有治理操作的最终执行器，强制延迟执行保证社区审查时间
/// @dev 🔒 不可变合约 — 时间锁是所有升级的守门人，自身必须不可变
///
/// 安全架构:
///   Governor 提案通过 → queue 到 TimeLock → 等待延迟期 → execute
///
///   权限层级:
///     Proposer (Governor 合约) → 可排队操作
///     Executor (任何人)       → 延迟到期后可触发执行
///     Admin   (TimeLock 自身) → 管理 proposer/executor 角色
///
///   延迟设定:
///     常规操作: 48 小时
///     紧急操作: 24 小时 (需 3/5 多签 + 80% 投票)
///
///   安全约束:
///     - 操作排队后到达 grace period (30 天) 仍未执行则过期
///     - 同一操作不可重复排队
///     - proposer 可取消已排队但未执行的操作
contract TimeLock {

    // ============ 常量 ============

    /// @notice 默认延迟: 48 小时
    uint256 public constant DEFAULT_DELAY = 48 hours;

    /// @notice 最小延迟: 24 小时 (紧急模式)
    uint256 public constant MINIMUM_DELAY = 24 hours;

    /// @notice 最大延迟: 30 天
    uint256 public constant MAXIMUM_DELAY = 30 days;

    /// @notice 操作有效期 (排队后 30 天内必须执行)
    uint256 public constant GRACE_PERIOD = 30 days;

    // ============ 状态变量 ============

    /// @notice 当前执行延迟
    uint256 public delay;

    /// @notice 管理员 (TimeLock 自身, 通过治理修改)
    address public admin;

    /// @notice 待定管理员 (两步转移)
    address public pendingAdmin;

    /// @notice 授权的提案者: address → bool
    mapping(address => bool) public proposers;

    /// @notice 授权的执行者: address → bool (address(0) 表示任何人可执行)
    mapping(address => bool) public executors;

    /// @notice 操作排队状态: operationHash → 计划执行时间 (0 = 未排队)
    mapping(bytes32 => uint256) public queuedOperations;

    // ============ 事件 ============

    event OperationQueued(
        bytes32 indexed operationHash,
        address indexed target,
        uint256 value,
        bytes data,
        uint256 executionTime
    );
    event OperationExecuted(
        bytes32 indexed operationHash,
        address indexed target,
        uint256 value,
        bytes data
    );
    event OperationCancelled(bytes32 indexed operationHash);
    event DelayUpdated(uint256 oldDelay, uint256 newDelay);
    event ProposerUpdated(address indexed proposer, bool authorized);
    event ExecutorUpdated(address indexed executor, bool authorized);
    event AdminTransferInitiated(address indexed currentAdmin, address indexed pendingAdmin);
    event AdminTransferred(address indexed oldAdmin, address indexed newAdmin);

    // ============ 修饰符 ============

    modifier onlyAdmin() {
        require(msg.sender == admin, "TimeLock: caller is not admin");
        _;
    }

    modifier onlyProposer() {
        require(proposers[msg.sender], "TimeLock: caller is not proposer");
        _;
    }

    modifier onlyExecutor() {
        // 如果 executors[address(0)] = true, 则任何人都可执行
        require(
            executors[msg.sender] || executors[address(0)],
            "TimeLock: caller is not executor"
        );
        _;
    }

    // ============ 构造函数 ============

    /// @param _delay       初始延迟时间 (秒)
    /// @param _proposers   初始提案者列表 (通常包含 Governor 合约)
    /// @param _executors   初始执行者列表 (通常设为 address(0) 让任何人可执行)
    constructor(
        uint256 _delay,
        address[] memory _proposers,
        address[] memory _executors
    ) {
        require(
            _delay >= MINIMUM_DELAY && _delay <= MAXIMUM_DELAY,
            "TimeLock: delay out of range"
        );

        delay = _delay;
        admin = address(this); // TimeLock 自身是管理员

        // 设置初始提案者
        for (uint256 i = 0; i < _proposers.length; i++) {
            require(_proposers[i] != address(0), "TimeLock: invalid proposer");
            proposers[_proposers[i]] = true;
            emit ProposerUpdated(_proposers[i], true);
        }

        // 设置初始执行者
        for (uint256 i = 0; i < _executors.length; i++) {
            executors[_executors[i]] = true;
            emit ExecutorUpdated(_executors[i], true);
        }
    }

    // ============ 核心操作 ============

    /// @notice 排队操作 (仅 Proposer / Governor)
    /// @param target 目标合约地址
    /// @param value  ETH 值
    /// @param data   调用数据
    /// @return operationHash 操作哈希
    function queueOperation(
        address target,
        uint256 value,
        bytes calldata data
    ) external onlyProposer returns (bytes32 operationHash) {
        uint256 executionTime = block.timestamp + delay;

        operationHash = _hashOperation(target, value, data, executionTime);
        require(queuedOperations[operationHash] == 0, "TimeLock: operation already queued");

        queuedOperations[operationHash] = executionTime;

        emit OperationQueued(operationHash, target, value, data, executionTime);
    }

    /// @notice 执行已到期的排队操作
    /// @param target 目标合约地址
    /// @param value  ETH 值
    /// @param data   调用数据
    /// @param executionTime 计划执行时间 (用于验证哈希)
    function executeOperation(
        address target,
        uint256 value,
        bytes calldata data,
        uint256 executionTime
    ) external payable onlyExecutor {
        bytes32 operationHash = _hashOperation(target, value, data, executionTime);

        // 验证操作已排队
        require(
            queuedOperations[operationHash] != 0,
            "TimeLock: operation not queued"
        );

        // 验证延迟已过
        require(
            block.timestamp >= executionTime,
            "TimeLock: operation not ready for execution"
        );

        // 验证未过期
        require(
            block.timestamp <= executionTime + GRACE_PERIOD,
            "TimeLock: operation expired"
        );

        // 清除排队状态
        delete queuedOperations[operationHash];

        // 执行
        (bool success, bytes memory result) = target.call{value: value}(data);
        require(success, string(abi.encodePacked("TimeLock: execution failed: ", result)));

        emit OperationExecuted(operationHash, target, value, data);
    }

    /// @notice 取消已排队的操作 (仅 Proposer)
    /// @param target 目标合约
    /// @param value  ETH 值
    /// @param data   调用数据
    /// @param executionTime 计划执行时间
    function cancelOperation(
        address target,
        uint256 value,
        bytes calldata data,
        uint256 executionTime
    ) external onlyProposer {
        bytes32 operationHash = _hashOperation(target, value, data, executionTime);
        require(queuedOperations[operationHash] != 0, "TimeLock: operation not queued");

        delete queuedOperations[operationHash];
        emit OperationCancelled(operationHash);
    }

    // ============ 批量操作 ============

    /// @notice 批量排队多个操作
    function queueBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata datas
    ) external onlyProposer returns (bytes32[] memory operationHashes) {
        uint256 length = targets.length;
        require(
            length == values.length && length == datas.length,
            "TimeLock: array length mismatch"
        );

        operationHashes = new bytes32[](length);
        uint256 executionTime = block.timestamp + delay;

        for (uint256 i = 0; i < length; i++) {
            bytes32 hash = _hashOperation(targets[i], values[i], datas[i], executionTime);
            require(queuedOperations[hash] == 0, "TimeLock: operation already queued");
            queuedOperations[hash] = executionTime;
            operationHashes[i] = hash;

            emit OperationQueued(hash, targets[i], values[i], datas[i], executionTime);
        }
    }

    /// @notice 批量执行多个操作
    function executeBatch(
        address[] calldata targets,
        uint256[] calldata values,
        bytes[] calldata datas,
        uint256 executionTime
    ) external payable onlyExecutor {
        uint256 length = targets.length;
        require(
            length == values.length && length == datas.length,
            "TimeLock: array length mismatch"
        );

        for (uint256 i = 0; i < length; i++) {
            bytes32 hash = _hashOperation(targets[i], values[i], datas[i], executionTime);
            require(queuedOperations[hash] != 0, "TimeLock: operation not queued");
            require(block.timestamp >= executionTime, "TimeLock: not ready");
            require(block.timestamp <= executionTime + GRACE_PERIOD, "TimeLock: expired");

            delete queuedOperations[hash];

            (bool success, bytes memory result) = targets[i].call{value: values[i]}(datas[i]);
            require(success, string(abi.encodePacked("TimeLock: batch execution failed: ", result)));

            emit OperationExecuted(hash, targets[i], values[i], datas[i]);
        }
    }

    // ============ 管理操作 (仅通过 TimeLock 自身治理) ============

    /// @notice 更新延迟时间 (必须通过 TimeLock 自身调用, 即经过治理流程)
    function setDelay(uint256 _newDelay) external onlyAdmin {
        require(
            _newDelay >= MINIMUM_DELAY && _newDelay <= MAXIMUM_DELAY,
            "TimeLock: delay out of range"
        );
        uint256 oldDelay = delay;
        delay = _newDelay;
        emit DelayUpdated(oldDelay, _newDelay);
    }

    /// @notice 添加/移除提案者
    function setProposer(address proposer, bool authorized) external onlyAdmin {
        require(proposer != address(0), "TimeLock: invalid proposer");
        proposers[proposer] = authorized;
        emit ProposerUpdated(proposer, authorized);
    }

    /// @notice 添加/移除执行者
    function setExecutor(address executor, bool authorized) external onlyAdmin {
        executors[executor] = authorized;
        emit ExecutorUpdated(executor, authorized);
    }

    /// @notice 发起管理员转移 (两步)
    function transferAdmin(address _pendingAdmin) external onlyAdmin {
        require(_pendingAdmin != address(0), "TimeLock: invalid pending admin");
        pendingAdmin = _pendingAdmin;
        emit AdminTransferInitiated(admin, _pendingAdmin);
    }

    /// @notice 接受管理员转移
    function acceptAdmin() external {
        require(msg.sender == pendingAdmin, "TimeLock: caller is not pending admin");
        address oldAdmin = admin;
        admin = pendingAdmin;
        pendingAdmin = address(0);
        emit AdminTransferred(oldAdmin, admin);
    }

    // ============ 查询操作 ============

    /// @notice 查询操作是否已排队
    function isQueued(bytes32 operationHash) external view returns (bool) {
        return queuedOperations[operationHash] != 0;
    }

    /// @notice 查询操作是否可执行 (已过延迟且未过期)
    function isReady(bytes32 operationHash) external view returns (bool) {
        uint256 execTime = queuedOperations[operationHash];
        if (execTime == 0) return false;
        return block.timestamp >= execTime && block.timestamp <= execTime + GRACE_PERIOD;
    }

    /// @notice 计算操作哈希
    function hashOperation(
        address target,
        uint256 value,
        bytes calldata data,
        uint256 executionTime
    ) external pure returns (bytes32) {
        return _hashOperation(target, value, data, executionTime);
    }

    // ============ 内部函数 ============

    function _hashOperation(
        address target,
        uint256 value,
        bytes calldata data,
        uint256 executionTime
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode(target, value, data, executionTime));
    }

    // ============ 接收 ETH ============

    receive() external payable {}
}
