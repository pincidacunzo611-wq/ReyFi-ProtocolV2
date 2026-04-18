// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "../interfaces/IVeREY.sol";

/// @title LiquidityMining - 流动性挖矿
/// @notice LP Token 质押挖矿 + veREY 加速 (最高 2.5x)
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 挖矿机制:
///   - 用户质押 LP Token 到本合约赚取 REY 奖励
///   - veREY 持有者享受最高 2.5x 的挖矿加速
///   - 使用 "每单位质押累积奖励" (Reward Per Share) 模式
///
/// veREY 加速公式:
///   boost = min(2.5, 1 + 1.5 × (userVeREY / totalVeREY))
///   实际奖励 = 基础奖励 × boost
contract LiquidityMining is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============
    uint256 public constant PRECISION = 1e18;
    uint256 public constant MAX_BOOST = 25e17; // 2.5x (scaled by 1e18)
    uint256 public constant BASE_BOOST = 1e18; // 1.0x

    // ============ 数据结构 ============

    /// @notice 挖矿池信息
    struct PoolInfo {
        address lpToken;           // LP Token 地址
        uint256 allocPoint;        // 分配权重
        uint256 lastRewardTime;    // 上次奖励结算时间
        uint256 accRewardPerShare; // 每单位质押的累积奖励
        uint256 totalStaked;       // 总质押量
    }

    /// @notice 用户质押信息
    struct UserInfo {
        uint256 amount;     // 质押的 LP Token 数量
        uint256 rewardDebt; // 已结算的奖励债务
    }

    // ============ 状态变量 ============

    IERC20 public reyToken;
    IVeREY public veREY;

    /// @notice 每秒全局 REY 奖励量
    uint256 public rewardPerSecond;
    /// @notice 所有池的总分配权重
    uint256 public totalAllocPoint;

    /// @notice 池信息列表
    PoolInfo[] public poolInfo;
    /// @notice 池ID → 用户 → 质押信息
    mapping(uint256 => mapping(address => UserInfo)) public userInfo;
    /// @notice LP Token → 池ID 映射（防止重复添加）
    mapping(address => bool) public lpTokenAdded;

    /// @notice GaugeController 合约地址 (有权修改 allocPoint)
    address public gaugeController;

    // ============ 事件 ============
    event PoolAdded(uint256 indexed pid, address lpToken, uint256 allocPoint);
    event PoolAllocPointUpdated(uint256 indexed pid, uint256 oldAllocPoint, uint256 newAllocPoint);
    event Staked(address indexed user, uint256 indexed pid, uint256 amount);
    event Unstaked(address indexed user, uint256 indexed pid, uint256 amount);
    event RewardClaimed(address indexed user, uint256 indexed pid, uint256 amount);
    event RewardRateUpdated(uint256 newRate);
    event GaugeControllerUpdated(address oldController, address newController);

    // ============ 修饰符 ============

    /// @notice 仅 Owner 或 GaugeController 可调用
    modifier onlyAuthorized() {
        require(
            msg.sender == owner() || msg.sender == gaugeController,
            "LiquidityMining: NOT_AUTHORIZED"
        );
        _;
    }

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _reyToken,
        address _veREY,
        uint256 _rewardPerSecond,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(_reyToken != address(0) && _veREY != address(0), "LiquidityMining: ZERO_ADDRESS");
        reyToken = IERC20(_reyToken);
        veREY = IVeREY(_veREY);
        rewardPerSecond = _rewardPerSecond;
    }

    // ============ 池管理 ============

    /// @notice 添加新的挖矿池
    function addPool(address _lpToken, uint256 _allocPoint) external onlyOwner {
        require(!lpTokenAdded[_lpToken], "LiquidityMining: LP_TOKEN_ALREADY_ADDED");
        lpTokenAdded[_lpToken] = true;
        totalAllocPoint += _allocPoint;

        poolInfo.push(PoolInfo({
            lpToken: _lpToken,
            allocPoint: _allocPoint,
            lastRewardTime: block.timestamp,
            accRewardPerShare: 0,
            totalStaked: 0
        }));
        emit PoolAdded(poolInfo.length - 1, _lpToken, _allocPoint);
    }

    /// @notice 更新池的分配权重
    /// @dev Owner 或 GaugeController 均可调用
    ///      GaugeController 在 advanceEpoch() 时自动推送投票权重
    function setPoolAllocPoint(uint256 _pid, uint256 _allocPoint) external onlyAuthorized {
        _updatePool(_pid);
        uint256 oldAllocPoint = poolInfo[_pid].allocPoint;
        totalAllocPoint = totalAllocPoint - oldAllocPoint + _allocPoint;
        poolInfo[_pid].allocPoint = _allocPoint;
        emit PoolAllocPointUpdated(_pid, oldAllocPoint, _allocPoint);
    }

    /// @notice 设置 GaugeController 合约地址
    /// @param _gaugeController GaugeController 合约地址 (可设为 address(0) 取消授权)
    function setGaugeController(address _gaugeController) external onlyOwner {
        address old = gaugeController;
        gaugeController = _gaugeController;
        emit GaugeControllerUpdated(old, _gaugeController);
    }

    /// @notice 获取指定池的 LP Token 地址
    /// @param _pid 池 ID
    /// @return LP Token 地址
    function getPoolLpToken(uint256 _pid) external view returns (address) {
        require(_pid < poolInfo.length, "LiquidityMining: INVALID_PID");
        return poolInfo[_pid].lpToken;
    }

    /// @notice 更新全局奖励速率
    function setRewardPerSecond(uint256 _rewardPerSecond) external onlyOwner {
        // 先更新所有池
        uint256 length = poolInfo.length;
        for (uint256 i = 0; i < length; i++) {
            _updatePool(i);
        }
        rewardPerSecond = _rewardPerSecond;
        emit RewardRateUpdated(_rewardPerSecond);
    }

    // ============ 质押操作 ============

    /// @notice 质押 LP Token
    function stake(uint256 _pid, uint256 _amount) external nonReentrant {
        PoolInfo storage pool = poolInfo[_pid];
        UserInfo storage user = userInfo[_pid][msg.sender];

        _updatePool(_pid);

        // 先领取已有奖励
        if (user.amount > 0) {
            uint256 pending = _pendingReward(_pid, msg.sender);
            if (pending > 0) {
                _safeRewardTransfer(msg.sender, pending);
                emit RewardClaimed(msg.sender, _pid, pending);
            }
        }

        if (_amount > 0) {
            IERC20(pool.lpToken).safeTransferFrom(msg.sender, address(this), _amount);
            user.amount += _amount;
            pool.totalStaked += _amount;
        }

        user.rewardDebt = (user.amount * pool.accRewardPerShare) / PRECISION;
        emit Staked(msg.sender, _pid, _amount);
    }

    /// @notice 解除质押 LP Token
    function unstake(uint256 _pid, uint256 _amount) external nonReentrant {
        UserInfo storage user = userInfo[_pid][msg.sender];
        require(user.amount >= _amount, "LiquidityMining: INSUFFICIENT_BALANCE");

        PoolInfo storage pool = poolInfo[_pid];
        _updatePool(_pid);

        // 领取奖励
        uint256 pending = _pendingReward(_pid, msg.sender);
        if (pending > 0) {
            _safeRewardTransfer(msg.sender, pending);
            emit RewardClaimed(msg.sender, _pid, pending);
        }

        if (_amount > 0) {
            user.amount -= _amount;
            pool.totalStaked -= _amount;
            IERC20(pool.lpToken).safeTransfer(msg.sender, _amount);
        }

        user.rewardDebt = (user.amount * pool.accRewardPerShare) / PRECISION;
        emit Unstaked(msg.sender, _pid, _amount);
    }

    /// @notice 仅领取奖励
    function claimReward(uint256 _pid) external nonReentrant {
        _updatePool(_pid);
        uint256 pending = _pendingReward(_pid, msg.sender);
        if (pending > 0) {
            UserInfo storage user = userInfo[_pid][msg.sender];
            user.rewardDebt = (user.amount * poolInfo[_pid].accRewardPerShare) / PRECISION;
            _safeRewardTransfer(msg.sender, pending);
            emit RewardClaimed(msg.sender, _pid, pending);
        }
    }

    // ============ 查询 ============

    /// @notice 查询用户待领取奖励 (含 veREY 加速)
    function pendingReward(uint256 _pid, address _user) external view returns (uint256) {
        PoolInfo memory pool = poolInfo[_pid];
        uint256 accRewardPerShare = pool.accRewardPerShare;

        if (block.timestamp > pool.lastRewardTime && pool.totalStaked > 0 && totalAllocPoint > 0) {
            uint256 elapsed = block.timestamp - pool.lastRewardTime;
            uint256 reward = (elapsed * rewardPerSecond * pool.allocPoint) / totalAllocPoint;
            accRewardPerShare += (reward * PRECISION) / pool.totalStaked;
        }

        UserInfo memory user = userInfo[_pid][_user];
        uint256 rawPending = (user.amount * accRewardPerShare / PRECISION) - user.rewardDebt;

        // 应用 veREY 加速
        uint256 boost = getBoost(_user);
        return (rawPending * boost) / PRECISION;
    }

    /// @notice 获取用户的 veREY 加速倍数
    /// @dev boost = min(2.5, 1 + 1.5 × userVeREY / totalVeREY)
    function getBoost(address _user) public view returns (uint256) {
        uint256 totalVe = veREY.totalSupply();
        if (totalVe == 0) return BASE_BOOST;

        uint256 userVe = veREY.balanceOf(_user);
        if (userVe == 0) return BASE_BOOST;

        // boost = 1e18 + 1.5e18 * userVe / totalVe
        uint256 boost = BASE_BOOST + (15e17 * userVe) / totalVe;
        return boost > MAX_BOOST ? MAX_BOOST : boost;
    }

    function poolLength() external view returns (uint256) {
        return poolInfo.length;
    }

    // ============ 内部函数 ============

    function _updatePool(uint256 _pid) internal {
        PoolInfo storage pool = poolInfo[_pid];
        if (block.timestamp <= pool.lastRewardTime) return;
        if (pool.totalStaked == 0 || totalAllocPoint == 0) {
            pool.lastRewardTime = block.timestamp;
            return;
        }

        uint256 elapsed = block.timestamp - pool.lastRewardTime;
        uint256 reward = (elapsed * rewardPerSecond * pool.allocPoint) / totalAllocPoint;
        pool.accRewardPerShare += (reward * PRECISION) / pool.totalStaked;
        pool.lastRewardTime = block.timestamp;
    }

    function _pendingReward(uint256 _pid, address _user) internal view returns (uint256) {
        PoolInfo memory pool = poolInfo[_pid];
        UserInfo memory user = userInfo[_pid][_user];
        uint256 rawPending = (user.amount * pool.accRewardPerShare / PRECISION) - user.rewardDebt;
        uint256 boost = getBoost(_user);
        return (rawPending * boost) / PRECISION;
    }

    function _safeRewardTransfer(address _to, uint256 _amount) internal {
        uint256 balance = reyToken.balanceOf(address(this));
        if (_amount > balance) _amount = balance;
        if (_amount > 0) reyToken.safeTransfer(_to, _amount);
    }

    // ============ 升级授权 ============
    function _authorizeUpgrade(address) internal override onlyOwner {}
}
