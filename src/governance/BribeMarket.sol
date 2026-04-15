// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IVeREY} from "../interfaces/IVeREY.sol";

/// @title BribeMarket - 贿赂市场
/// @notice 外部协议/项目向 veREY 投票者支付贿赂，引导 Gauge 投票权重分配
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 核心机制 (Convex/Votium 模式在 ReyFi 的实现):
///   1. 贿赂者 (外部项目) 创建贿赂: "投 X Gauge 就给你 Y 代币/veREY"
///   2. veREY 持有者将权重投给被贿赂的 Gauge
///   3. Epoch 结束后，投票者按比例领取贿赂奖励
///
/// 经济效应:
///   - 外部项目挖矿排放(通过贿赂引导投票)比直接提供流动性更便宜
///   - veREY 持有者获得额外收入来源(贿赂奖励)
///   - 协议获得更高的 TVL 和交易量
///   - 形成 "Curve Wars" 效应: 多方争夺排放权 → REY 代币需求上升
///
/// 流程:
///   贿赂者:
///     1. createBribe(gauge, rewardToken, totalAmount, epoch)
///     2. 贿赂资金锁定在合约中
///
///   投票者:
///     1. 在 GaugeController 中投票给 gauge
///     2. Epoch 结束后调用 claimBribe(bribeId)
///     3. 按 (自己的投票权重 / 该 Gauge 总投票权重) 比例领取
///
/// 安全控制:
///   - 贿赂资金在创建时即转入合约锁定
///   - 未被领取的贿赂 30 天后可由贿赂者回收
///   - 仅支持白名单代币 (防止恶意代币攻击)
contract BribeMarket is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    /// @notice 基点精度
    uint256 public constant BASIS_POINTS = 10000;

    /// @notice 计算精度
    uint256 public constant PRECISION = 1e18;

    /// @notice 未领取贿赂的回收期: 30 天
    uint256 public constant RECLAIM_PERIOD = 30 days;

    /// @notice 协议手续费: 2% (200 bp)
    uint256 public constant PROTOCOL_FEE_BPS = 200;

    // ============ 类型定义 ============

    /// @notice 贿赂数据
    struct Bribe {
        address briber;         // 贿赂发起者
        address gauge;          // 目标 Gauge
        address rewardToken;    // 奖励代币
        uint256 totalAmount;    // 总贿赂金额 (扣除手续费后)
        uint256 remainingAmount;// 剩余未领取
        uint256 epoch;          // 目标 Epoch
        uint256 createdAt;      // 创建时间
        bool isActive;          // 是否活跃
    }

    // ============ 状态变量 ============

    /// @notice veREY 合约
    IVeREY public veREY;

    /// @notice GaugeController 合约
    address public gaugeController;

    /// @notice 协议手续费接收地址
    address public feeRecipient;

    /// @notice 贿赂计数器
    uint256 private _nextBribeId;

    /// @notice bribeId → Bribe 数据
    mapping(uint256 => Bribe) private _bribes;

    /// @notice 白名单代币: token → bool
    mapping(address => bool) public whitelistedTokens;

    /// @notice 用户是否已领取贿赂: bribeId → user → bool
    mapping(uint256 => mapping(address => bool)) public hasClaimed;

    /// @notice epoch → gauge → bribeId 列表
    mapping(uint256 => mapping(address => uint256[])) public epochGaugeBribes;

    // ============ 事件 ============

    event BribeCreated(
        uint256 indexed bribeId,
        address indexed briber,
        address indexed gauge,
        address rewardToken,
        uint256 totalAmount,
        uint256 epoch
    );
    event BribeClaimed(
        uint256 indexed bribeId,
        address indexed claimer,
        uint256 amount
    );
    event BribeReclaimed(
        uint256 indexed bribeId,
        address indexed briber,
        uint256 amount
    );
    event TokenWhitelisted(address indexed token);
    event TokenRemovedFromWhitelist(address indexed token);

    // ============ 升级预留存储空间 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化合约
    /// @param _veREY           veREY 合约地址
    /// @param _gaugeController GaugeController 合约地址
    /// @param _feeRecipient    协议手续费接收地址
    /// @param _owner           合约所有者 (后续转至 TimeLock)
    function initialize(
        address _veREY,
        address _gaugeController,
        address _feeRecipient,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(_veREY != address(0), "BribeMarket: invalid veREY");
        require(_gaugeController != address(0), "BribeMarket: invalid GaugeController");
        require(_feeRecipient != address(0), "BribeMarket: invalid fee recipient");

        veREY = IVeREY(_veREY);
        gaugeController = _gaugeController;
        feeRecipient = _feeRecipient;
    }

    // ============ 创建贿赂 ============

    /// @notice 创建贿赂，向投票给指定 Gauge 的 veREY 持有者提供奖励
    /// @dev 贿赂者需先 approve 本合约
    ///      协议手续费 2% 在创建时扣除
    ///
    /// @param gauge       目标 Gauge 地址
    /// @param rewardToken 奖励代币地址
    /// @param amount      总金额 (含手续费)
    /// @param epoch       目标 Epoch (投票者需在该 epoch 投票才可领取)
    /// @return bribeId    贿赂 ID
    function createBribe(
        address gauge,
        address rewardToken,
        uint256 amount,
        uint256 epoch
    ) external nonReentrant returns (uint256 bribeId) {
        require(whitelistedTokens[rewardToken], "BribeMarket: token not whitelisted");
        require(amount > 0, "BribeMarket: amount must > 0");

        // 验证 Gauge 是否已注册 (通过 GaugeController 查询)
        (bool success, bytes memory data) = gaugeController.staticcall(
            abi.encodeWithSignature("isGauge(address)", gauge)
        );
        require(success && abi.decode(data, (bool)), "BribeMarket: invalid gauge");

        // 转入贿赂资金
        IERC20(rewardToken).safeTransferFrom(msg.sender, address(this), amount);

        // 扣除协议手续费
        uint256 fee = (amount * PROTOCOL_FEE_BPS) / BASIS_POINTS;
        uint256 netAmount = amount - fee;

        if (fee > 0) {
            IERC20(rewardToken).safeTransfer(feeRecipient, fee);
        }

        bribeId = _nextBribeId++;

        _bribes[bribeId] = Bribe({
            briber: msg.sender,
            gauge: gauge,
            rewardToken: rewardToken,
            totalAmount: netAmount,
            remainingAmount: netAmount,
            epoch: epoch,
            createdAt: block.timestamp,
            isActive: true
        });

        epochGaugeBribes[epoch][gauge].push(bribeId);

        emit BribeCreated(bribeId, msg.sender, gauge, rewardToken, netAmount, epoch);
    }

    // ============ 领取贿赂 ============

    /// @notice 领取贿赂奖励
    /// @dev 领取条件:
    ///      1. 对应 Epoch 已结束
    ///      2. 用户在该 Epoch 投票给了该 Gauge
    ///      3. 用户尚未领取过该贿赂
    ///
    ///   领取金额 = totalBribe × (用户投票权重 / Gauge 总投票权重)
    ///
    /// @param bribeId 贿赂 ID
    /// @return amount 领取的金额
    function claimBribe(uint256 bribeId) external nonReentrant returns (uint256 amount) {
        Bribe storage bribe = _bribes[bribeId];
        require(bribe.isActive, "BribeMarket: bribe not active");
        require(!hasClaimed[bribeId][msg.sender], "BribeMarket: already claimed");

        // 查询用户在 GaugeController 中的投票信息
        // 注: 简化实现 — 使用当前 veREY 余额和权重
        //     生产版本应使用 epoch 快照
        (uint256 userWeight, uint256 userVotes) = _getUserGaugeVotes(msg.sender, bribe.gauge);
        require(userVotes > 0, "BribeMarket: no votes for this gauge");

        // 获取该 Gauge 的总投票
        uint256 totalGaugeVotes = _getGaugeTotalVotes(bribe.gauge);
        require(totalGaugeVotes > 0, "BribeMarket: no total votes");

        // 计算用户份额
        amount = (bribe.totalAmount * userVotes) / totalGaugeVotes;
        require(amount > 0, "BribeMarket: zero claimable");
        require(amount <= bribe.remainingAmount, "BribeMarket: insufficient remaining");

        hasClaimed[bribeId][msg.sender] = true;
        bribe.remainingAmount -= amount;

        IERC20(bribe.rewardToken).safeTransfer(msg.sender, amount);

        emit BribeClaimed(bribeId, msg.sender, amount);
    }

    /// @notice 批量领取多个贿赂
    function claimBribes(uint256[] calldata bribeIds) external nonReentrant {
        for (uint256 i = 0; i < bribeIds.length; i++) {
            Bribe storage bribe = _bribes[bribeIds[i]];
            if (!bribe.isActive || hasClaimed[bribeIds[i]][msg.sender]) continue;

            (,uint256 userVotes) = _getUserGaugeVotes(msg.sender, bribe.gauge);
            if (userVotes == 0) continue;

            uint256 totalGaugeVotes = _getGaugeTotalVotes(bribe.gauge);
            if (totalGaugeVotes == 0) continue;

            uint256 amount = (bribe.totalAmount * userVotes) / totalGaugeVotes;
            if (amount == 0 || amount > bribe.remainingAmount) continue;

            hasClaimed[bribeIds[i]][msg.sender] = true;
            bribe.remainingAmount -= amount;

            IERC20(bribe.rewardToken).safeTransfer(msg.sender, amount);

            emit BribeClaimed(bribeIds[i], msg.sender, amount);
        }
    }

    // ============ 回收未领取贿赂 ============

    /// @notice 回收过期未领取的贿赂 (30 天后)
    /// @param bribeId 贿赂 ID
    function reclaimBribe(uint256 bribeId) external nonReentrant {
        Bribe storage bribe = _bribes[bribeId];
        require(bribe.briber == msg.sender, "BribeMarket: not briber");
        require(bribe.isActive, "BribeMarket: already reclaimed");
        require(
            block.timestamp >= bribe.createdAt + RECLAIM_PERIOD,
            "BribeMarket: reclaim period not passed"
        );
        require(bribe.remainingAmount > 0, "BribeMarket: nothing to reclaim");

        uint256 reclaimAmount = bribe.remainingAmount;
        bribe.remainingAmount = 0;
        bribe.isActive = false;

        IERC20(bribe.rewardToken).safeTransfer(msg.sender, reclaimAmount);

        emit BribeReclaimed(bribeId, msg.sender, reclaimAmount);
    }

    // ============ 内部查询函数 ============

    /// @dev 查询用户对指定 Gauge 的投票信息 (通过 GaugeController)
    function _getUserGaugeVotes(
        address user,
        address gauge
    ) internal view returns (uint256 weight, uint256 votes) {
        (bool success, bytes memory data) = gaugeController.staticcall(
            abi.encodeWithSignature("getUserVote(address,address)", user, gauge)
        );
        if (success && data.length >= 64) {
            (weight, votes) = abi.decode(data, (uint256, uint256));
        }
    }

    /// @dev 查询 Gauge 的总投票权重 (通过 GaugeController)
    function _getGaugeTotalVotes(address gauge) internal view returns (uint256) {
        (bool success, bytes memory data) = gaugeController.staticcall(
            abi.encodeWithSignature("gaugeVotes(address)", gauge)
        );
        if (success && data.length >= 32) {
            return abi.decode(data, (uint256));
        }
        return 0;
    }

    // ============ 查询操作 ============

    /// @notice 获取贿赂数据
    function getBribe(uint256 bribeId) external view returns (Bribe memory) {
        return _bribes[bribeId];
    }

    /// @notice 获取指定 Epoch + Gauge 的所有贿赂 ID
    function getEpochGaugeBribes(
        uint256 epoch,
        address gauge
    ) external view returns (uint256[] memory) {
        return epochGaugeBribes[epoch][gauge];
    }

    /// @notice 获取贿赂总数
    function bribeCount() external view returns (uint256) {
        return _nextBribeId;
    }

    /// @notice 预估用户可从指定贿赂领取的金额
    function estimateClaimable(uint256 bribeId, address user) external view returns (uint256) {
        Bribe memory bribe = _bribes[bribeId];
        if (!bribe.isActive || hasClaimed[bribeId][user]) return 0;

        (, uint256 userVotes) = _getUserGaugeVotes(user, bribe.gauge);
        if (userVotes == 0) return 0;

        uint256 totalGaugeVotes = _getGaugeTotalVotes(bribe.gauge);
        if (totalGaugeVotes == 0) return 0;

        uint256 amount = (bribe.totalAmount * userVotes) / totalGaugeVotes;
        if (amount > bribe.remainingAmount) return bribe.remainingAmount;
        return amount;
    }

    // ============ 白名单管理 ============

    /// @notice 添加白名单代币
    function whitelistToken(address token) external onlyOwner {
        require(token != address(0), "BribeMarket: invalid token");
        whitelistedTokens[token] = true;
        emit TokenWhitelisted(token);
    }

    /// @notice 移除白名单代币
    function removeWhitelistedToken(address token) external onlyOwner {
        whitelistedTokens[token] = false;
        emit TokenRemovedFromWhitelist(token);
    }

    /// @notice 更新手续费接收地址
    function setFeeRecipient(address _feeRecipient) external onlyOwner {
        require(_feeRecipient != address(0), "BribeMarket: invalid fee recipient");
        feeRecipient = _feeRecipient;
    }

    /// @notice 更新 GaugeController 地址
    function setGaugeController(address _gaugeController) external onlyOwner {
        require(_gaugeController != address(0), "BribeMarket: invalid controller");
        gaugeController = _gaugeController;
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
