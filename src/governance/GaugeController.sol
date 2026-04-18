// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IVeREY} from "../interfaces/IVeREY.sol";
import {ILiquidityMining} from "../interfaces/ILiquidityMining.sol";

/// @title GaugeController - 量表控制器
/// @notice veREY 持有者投票决定各流动性池的 REY 挖矿奖励分配
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 核心机制 (Curve-style Gauge Voting):
///   每周 REY 排放总量: 全局设定 (如 1,000,000 REY/周)
///   veREY 持有者每 epoch 投票分配各 Gauge (流动性池) 的权重
///   投票权重 = veREY 余额 (可分配到多个 Gauge)
///
/// Epoch 机制:
///   每个 epoch = 7 天
///   epoch 开始时锁定上一 epoch 的投票结果
///   新 epoch 期间的投票将影响下一 epoch 的分配
///
/// 示例:
///   veREY 总投票权重: 10,000,000
///   ETH/USDC Gauge 获得 3,500,000 权重 → 35% 排放
///   REY/ETH  Gauge 获得 2,500,000 权重 → 25% 排放
///   ...
///
/// 贿赂市场联动:
///   外部协议可通过 BribeMarket 向投票者支付贿赂
///   引导 veREY 投票者将权重分配到特定 Gauge
///   这是 "Curve Wars" 经济模型在 ReyFi 的实现
contract GaugeController is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {

    // ============ 常量 ============

    /// @notice 基点精度
    uint256 public constant BASIS_POINTS = 10000;

    /// @notice Epoch 时长: 7 天
    uint256 public constant EPOCH_DURATION = 7 days;

    /// @notice 单个用户分配给单个 Gauge 的最大权重: 100% (10000 bp)
    uint256 public constant MAX_WEIGHT_PER_GAUGE = 10000;

    // ============ 状态变量 ============

    /// @notice veREY 合约
    IVeREY public veREY;

    /// @notice 每周 REY 排放总量 (可由 DAO 调整)
    uint256 public weeklyEmission;

    /// @notice Epoch 起始时间
    uint256 public epochStartTime;

    /// @notice 当前 Epoch 编号
    uint256 public currentEpoch;

    // --- Gauge 管理 ---

    /// @notice 已注册的 Gauge (LP Token / 流动性池) 列表
    address[] public gauges;

    /// @notice Gauge 地址 → 是否已注册
    mapping(address => bool) public isGauge;

    /// @notice Gauge 地址 → 是否活跃
    mapping(address => bool) public isGaugeActive;

    // --- 投票追踪 ---

    /// @notice 用户 → Gauge → 分配的权重 (基点, 所有 Gauge 总和 <= 10000)
    mapping(address => mapping(address => uint256)) public userGaugeWeight;

    /// @notice 用户 → 已分配的权重总和 (基点)
    mapping(address => uint256) public userTotalWeight;

    /// @notice Gauge → 当前 epoch 获得的总投票权重 (veREY 单位)
    mapping(address => uint256) public gaugeVotes;

    /// @notice 所有 Gauge 投票权重总和
    uint256 public totalVotes;

    // --- 投票者追踪 (用于 updateWeights) ---

    /// @notice 所有投过票的用户列表
    address[] public voters;

    /// @notice 用户 → 是否已在 voters 列表中
    mapping(address => bool) public isVoter;

    /// @notice 用户 → 上次记录的 veREY 余额 (用于检测变化)
    mapping(address => uint256) public lastRecordedVeREY;

    // --- 历史记录 ---

    /// @notice epoch → Gauge → 确定的最终权重 (基点)
    mapping(uint256 => mapping(address => uint256)) public epochGaugeWeights;

    /// @notice epoch → 总排放量
    mapping(uint256 => uint256) public epochEmission;

    // --- LiquidityMining 集成 (权重推送) ---

    /// @notice LiquidityMining 合约引用
    ILiquidityMining public liquidityMining;

    /// @notice Gauge 地址 → LiquidityMining 池 ID
    mapping(address => uint256) public gaugePoolId;

    /// @notice Gauge 地址 → 是否已设置池 ID 映射
    mapping(address => bool) public gaugePoolIdSet;

    // ============ 事件 ============

    event GaugeAdded(address indexed gauge);
    event GaugeDeactivated(address indexed gauge);
    event GaugeReactivated(address indexed gauge);
    event VoteAllocated(
        address indexed voter,
        address indexed gauge,
        uint256 weight,
        uint256 veREYAmount
    );
    event VoteReset(address indexed voter);
    event WeightsUpdated(address indexed user, uint256 oldVeREY, uint256 newVeREY);
    event AllWeightsUpdated(uint256 usersUpdated, uint256 newTotalVotes);
    event EpochAdvanced(uint256 indexed epoch, uint256 totalVotes, uint256 emission);
    event WeeklyEmissionUpdated(uint256 oldEmission, uint256 newEmission);
    event WeightsApplied(uint256 indexed epoch, uint256 gaugesUpdated);
    event LiquidityMiningUpdated(address oldLM, address newLM);
    event GaugePoolIdSet(address indexed gauge, uint256 pid);

    // ============ 升级预留存储空间 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化合约
    /// @param _veREY           veREY 合约地址
    /// @param _weeklyEmission  每周 REY 排放总量
    /// @param _owner           合约所有者 (后续转至 TimeLock)
    function initialize(
        address _veREY,
        uint256 _weeklyEmission,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(_veREY != address(0), "GaugeController: invalid veREY");
        require(_weeklyEmission > 0, "GaugeController: emission must > 0");

        veREY = IVeREY(_veREY);
        weeklyEmission = _weeklyEmission;
        epochStartTime = block.timestamp;
        currentEpoch = 0;
    }

    // ============ Gauge 管理 ============

    /// @notice 注册新的 Gauge (流动性池)
    /// @param gauge Gauge 地址 (通常是 LP Token / Pool 地址)
    function addGauge(address gauge) external onlyOwner {
        require(gauge != address(0), "GaugeController: invalid gauge");
        require(!isGauge[gauge], "GaugeController: gauge already registered");

        gauges.push(gauge);
        isGauge[gauge] = true;
        isGaugeActive[gauge] = true;

        emit GaugeAdded(gauge);
    }

    /// @notice 停用 Gauge (不再接受新投票, 已有投票保留到 epoch 结束)
    function deactivateGauge(address gauge) external onlyOwner {
        require(isGauge[gauge], "GaugeController: gauge not registered");
        require(isGaugeActive[gauge], "GaugeController: gauge already inactive");

        isGaugeActive[gauge] = false;
        emit GaugeDeactivated(gauge);
    }

    /// @notice 重新激活 Gauge
    function reactivateGauge(address gauge) external onlyOwner {
        require(isGauge[gauge], "GaugeController: gauge not registered");
        require(!isGaugeActive[gauge], "GaugeController: gauge already active");

        isGaugeActive[gauge] = true;
        emit GaugeReactivated(gauge);
    }

    // ============ 投票 ============

    /// @notice 分配投票权重到指定 Gauge
    /// @dev 用户的 veREY 余额按权重比例分配到各 Gauge
    ///      例: 用户有 10000 veREY, 分配 50% 给 ETH/USDC → 5000 veREY 投票权
    ///
    /// @param gauge  Gauge 地址
    /// @param weight 分配的权重 (基点, 0-10000)
    function vote(address gauge, uint256 weight) external nonReentrant {
        require(isGaugeActive[gauge], "GaugeController: gauge not active");
        require(weight <= MAX_WEIGHT_PER_GAUGE, "GaugeController: weight exceeds max");

        uint256 veREYBalance = veREY.balanceOf(msg.sender);
        require(veREYBalance > 0, "GaugeController: no veREY balance");

        // 移除旧投票
        uint256 oldWeight = userGaugeWeight[msg.sender][gauge];
        if (oldWeight > 0) {
            uint256 oldVotes = (veREYBalance * oldWeight) / BASIS_POINTS;
            gaugeVotes[gauge] -= oldVotes;
            totalVotes -= oldVotes;
            userTotalWeight[msg.sender] -= oldWeight;
        }

        // 检查总权重不超过 100%
        require(
            userTotalWeight[msg.sender] + weight <= BASIS_POINTS,
            "GaugeController: total weight exceeds 100%"
        );

        // 设置新投票
        userGaugeWeight[msg.sender][gauge] = weight;
        userTotalWeight[msg.sender] += weight;

        uint256 newVotes = (veREYBalance * weight) / BASIS_POINTS;
        gaugeVotes[gauge] += newVotes;
        totalVotes += newVotes;

        // 追踪投票者
        _trackVoter(msg.sender);
        lastRecordedVeREY[msg.sender] = veREYBalance;

        emit VoteAllocated(msg.sender, gauge, weight, newVotes);
    }

    /// @notice 批量投票: 同时分配权重到多个 Gauge
    /// @param _gauges  Gauge 地址列表
    /// @param weights  对应的权重列表 (基点)
    function voteBatch(
        address[] calldata _gauges,
        uint256[] calldata weights
    ) external nonReentrant {
        require(_gauges.length == weights.length, "GaugeController: array mismatch");

        uint256 veREYBalance = veREY.balanceOf(msg.sender);
        require(veREYBalance > 0, "GaugeController: no veREY balance");

        // 先清除所有旧投票
        _resetUserVotes(msg.sender, veREYBalance);

        // 设置新投票
        uint256 totalWeight = 0;
        for (uint256 i = 0; i < _gauges.length; i++) {
            require(isGaugeActive[_gauges[i]], "GaugeController: gauge not active");
            require(weights[i] <= MAX_WEIGHT_PER_GAUGE, "GaugeController: weight exceeds max");

            totalWeight += weights[i];
            require(totalWeight <= BASIS_POINTS, "GaugeController: total weight exceeds 100%");

            userGaugeWeight[msg.sender][_gauges[i]] = weights[i];

            uint256 votes = (veREYBalance * weights[i]) / BASIS_POINTS;
            gaugeVotes[_gauges[i]] += votes;
            totalVotes += votes;

            emit VoteAllocated(msg.sender, _gauges[i], weights[i], votes);
        }

        userTotalWeight[msg.sender] = totalWeight;

        // 追踪投票者
        _trackVoter(msg.sender);
        lastRecordedVeREY[msg.sender] = veREYBalance;
    }

    /// @notice 重置用户的所有投票
    function resetVotes() external nonReentrant {
        uint256 veREYBalance = veREY.balanceOf(msg.sender);
        _resetUserVotes(msg.sender, veREYBalance);
        emit VoteReset(msg.sender);
    }

    /// @dev 内部: 清除用户对所有 Gauge 的投票
    function _resetUserVotes(address user, uint256 veREYBalance) internal {
        uint256 gaugeCount = gauges.length;
        for (uint256 i = 0; i < gaugeCount; i++) {
            uint256 w = userGaugeWeight[user][gauges[i]];
            if (w > 0) {
                uint256 oldVotes = (veREYBalance * w) / BASIS_POINTS;
                gaugeVotes[gauges[i]] -= oldVotes;
                totalVotes -= oldVotes;
                userGaugeWeight[user][gauges[i]] = 0;
            }
        }
        userTotalWeight[user] = 0;
        lastRecordedVeREY[user] = 0;
    }

    /// @dev 内部: 将用户加入 voters 列表 (如果尚未加入)
    function _trackVoter(address user) internal {
        if (!isVoter[user]) {
            voters.push(user);
            isVoter[user] = true;
        }
    }

    // ============ 权重更新 (veREY 衰减同步) ============

    /// @notice 更新单个用户的投票权重
    /// @dev 当用户的 veREY 余额因时间衰减而变化时，
    ///      需要调用此函数同步 gaugeVotes 和 totalVotes
    ///      任何人均可调用 (无权限限制，保证透明性)
    /// @param user 需要更新的用户地址
    function updateUserWeight(address user) public {
        uint256 currentVeREY = veREY.balanceOf(user);
        uint256 oldVeREY = lastRecordedVeREY[user];

        // 如果 veREY 余额没有变化则跳过
        if (currentVeREY == oldVeREY) return;

        uint256 gaugeCount_ = gauges.length;
        for (uint256 i = 0; i < gaugeCount_; i++) {
            uint256 w = userGaugeWeight[user][gauges[i]];
            if (w == 0) continue;

            // 扣除旧投票贡献
            uint256 oldVotes = (oldVeREY * w) / BASIS_POINTS;
            gaugeVotes[gauges[i]] -= oldVotes;
            totalVotes -= oldVotes;

            // 添加新投票贡献
            uint256 newVotes = (currentVeREY * w) / BASIS_POINTS;
            gaugeVotes[gauges[i]] += newVotes;
            totalVotes += newVotes;
        }

        lastRecordedVeREY[user] = currentVeREY;

        // 如果 veREY 归零且无权重分配，可清除权重追踪
        if (currentVeREY == 0 && userTotalWeight[user] > 0) {
            _resetUserVotes(user, 0); // veREY 已为 0，oldVotes 计算为 0，仅清除 mapping
            // 需要手动清除 userTotalWeight 和 gaugeWeight (已在上面扣除了投票)
            for (uint256 i = 0; i < gaugeCount_; i++) {
                userGaugeWeight[user][gauges[i]] = 0;
            }
            userTotalWeight[user] = 0;
        }

        emit WeightsUpdated(user, oldVeREY, currentVeREY);
    }

    /// @notice 批量更新多个用户的投票权重
    /// @param users 需要更新的用户地址列表
    function updateWeights(address[] calldata users) external {
        for (uint256 i = 0; i < users.length; i++) {
            updateUserWeight(users[i]);
        }
    }

    /// @notice 更新所有已注册投票者的权重
    /// @dev 在推进 Epoch 前调用以确保权重准确反映当前 veREY 余额
    ///      ⚠️ Gas 消耗大: 仅在投票者数量可控时调用
    function updateAllWeights() external {
        uint256 voterCount = voters.length;
        uint256 updated = 0;

        for (uint256 i = 0; i < voterCount; i++) {
            uint256 oldVeREY = lastRecordedVeREY[voters[i]];
            uint256 currentVeREY = veREY.balanceOf(voters[i]);

            if (currentVeREY != oldVeREY) {
                updateUserWeight(voters[i]);
                updated++;
            }
        }

        emit AllWeightsUpdated(updated, totalVotes);
    }

    /// @notice 获取投票者总数
    function voterCount() external view returns (uint256) {
        return voters.length;
    }

    // ============ Epoch 推进 ============

    /// @notice 推进到下一 Epoch，锁定当前投票结果
    /// @dev 任何人可调用 (Gas 激励或自动化)
    ///      生产环境应使用 Chainlink Keepers / Gelato 自动调用
    function advanceEpoch() external {
        require(
            block.timestamp >= epochStartTime + EPOCH_DURATION,
            "GaugeController: epoch not ended"
        );

        // 冻结当前 epoch 的权重分配
        uint256 gaugeCount = gauges.length;
        for (uint256 i = 0; i < gaugeCount; i++) {
            address gauge = gauges[i];
            if (totalVotes > 0) {
                epochGaugeWeights[currentEpoch][gauge] =
                    (gaugeVotes[gauge] * BASIS_POINTS) / totalVotes;
            } else {
                epochGaugeWeights[currentEpoch][gauge] = 0;
            }
        }

        epochEmission[currentEpoch] = weeklyEmission;

        emit EpochAdvanced(currentEpoch, totalVotes, weeklyEmission);

        // 推进 epoch
        currentEpoch++;
        epochStartTime = block.timestamp;

        // 自动将投票权重推送到 LiquidityMining
        if (address(liquidityMining) != address(0)) {
            _applyWeights(currentEpoch - 1);
        }
    }

    // ============ 查询操作 ============

    /// @notice 获取指定 Gauge 在当前投票中的权重占比 (基点)
    function getGaugeWeight(address gauge) external view returns (uint256) {
        if (totalVotes == 0) return 0;
        return (gaugeVotes[gauge] * BASIS_POINTS) / totalVotes;
    }

    /// @notice 获取指定 Gauge 在当前 epoch 应分配的 REY 排放量
    function getGaugeEmission(address gauge) external view returns (uint256) {
        if (totalVotes == 0) return 0;
        return (weeklyEmission * gaugeVotes[gauge]) / totalVotes;
    }

    /// @notice 获取指定 epoch 中 Gauge 的已确定权重
    function getEpochGaugeWeight(uint256 epoch, address gauge) external view returns (uint256) {
        return epochGaugeWeights[epoch][gauge];
    }

    /// @notice 获取指定 epoch 中 Gauge 的 REY 排放量
    function getEpochGaugeEmission(uint256 epoch, address gauge) external view returns (uint256) {
        uint256 weight = epochGaugeWeights[epoch][gauge];
        uint256 emission = epochEmission[epoch];
        return (emission * weight) / BASIS_POINTS;
    }

    /// @notice 获取所有 Gauge 列表
    function getGauges() external view returns (address[] memory) {
        return gauges;
    }

    /// @notice 获取 Gauge 数量
    function gaugeCount() external view returns (uint256) {
        return gauges.length;
    }

    /// @notice 获取当前 epoch 剩余时间
    function timeUntilNextEpoch() external view returns (uint256) {
        uint256 endTime = epochStartTime + EPOCH_DURATION;
        if (block.timestamp >= endTime) return 0;
        return endTime - block.timestamp;
    }

    /// @notice 获取用户在指定 Gauge 的投票信息
    function getUserVote(
        address user,
        address gauge
    ) external view returns (uint256 weight, uint256 votes) {
        weight = userGaugeWeight[user][gauge];
        uint256 veREYBalance = veREY.balanceOf(user);
        votes = (veREYBalance * weight) / BASIS_POINTS;
    }

    // ============ 管理操作 ============

    /// @notice 更新每周 REY 排放总量
    function setWeeklyEmission(uint256 _emission) external onlyOwner {
        require(_emission > 0, "GaugeController: emission must > 0");
        uint256 oldEmission = weeklyEmission;
        weeklyEmission = _emission;
        emit WeeklyEmissionUpdated(oldEmission, _emission);
    }

    /// @notice 设置 LiquidityMining 合约地址
    /// @param _liquidityMining LiquidityMining 合约地址
    function setLiquidityMining(address _liquidityMining) external onlyOwner {
        address old = address(liquidityMining);
        liquidityMining = ILiquidityMining(_liquidityMining);
        emit LiquidityMiningUpdated(old, _liquidityMining);
    }

    /// @notice 绑定 Gauge 地址与 LiquidityMining 池 ID 的映射
    /// @param gauge Gauge 地址 (通常是 LP Token / Pool 地址)
    /// @param pid   LiquidityMining 中对应的池 ID
    function setGaugePoolId(address gauge, uint256 pid) external onlyOwner {
        require(isGauge[gauge], "GaugeController: gauge not registered");
        gaugePoolId[gauge] = pid;
        gaugePoolIdSet[gauge] = true;
        emit GaugePoolIdSet(gauge, pid);
    }

    /// @notice 批量绑定 Gauge → Pool ID 映射
    /// @param _gauges Gauge 地址列表
    /// @param pids    对应的池 ID 列表
    function setGaugePoolIdBatch(
        address[] calldata _gauges,
        uint256[] calldata pids
    ) external onlyOwner {
        require(_gauges.length == pids.length, "GaugeController: array mismatch");
        for (uint256 i = 0; i < _gauges.length; i++) {
            require(isGauge[_gauges[i]], "GaugeController: gauge not registered");
            gaugePoolId[_gauges[i]] = pids[i];
            gaugePoolIdSet[_gauges[i]] = true;
            emit GaugePoolIdSet(_gauges[i], pids[i]);
        }
    }

    // ============ 权重推送 ============

    /// @notice 手动将指定 epoch 的投票权重推送到 LiquidityMining
    /// @dev 通常由 advanceEpoch() 自动调用，也可手动触发
    /// @param epoch 要应用的 epoch 编号
    function applyWeights(uint256 epoch) external {
        require(address(liquidityMining) != address(0), "GaugeController: LM not set");
        require(epoch < currentEpoch, "GaugeController: epoch not finalized");
        _applyWeights(epoch);
    }

    /// @dev 内部: 将 epoch 权重写入 LiquidityMining 的 allocPoint
    function _applyWeights(uint256 epoch) internal {
        uint256 gaugeLen = gauges.length;
        uint256 updated = 0;

        for (uint256 i = 0; i < gaugeLen; i++) {
            address gauge = gauges[i];

            // 跳过未绑定池 ID 的 Gauge (可能是未来的 Lending/Vault 池)
            if (!gaugePoolIdSet[gauge]) continue;

            uint256 pid = gaugePoolId[gauge];
            uint256 weight = epochGaugeWeights[epoch][gauge];
            // weight 是基点 (0-10000)，直接作为 allocPoint

            liquidityMining.setPoolAllocPoint(pid, weight);
            updated++;
        }

        emit WeightsApplied(epoch, updated);
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
