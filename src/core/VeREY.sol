// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IVeREY.sol";

/// @title VeREY - 投票托管代币
/// @notice 用户锁定 REY 获得 veREY，权重随时间线性衰减
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 核心公式:
///   veREY = REY_amount × (remaining_days / MAX_LOCK_DURATION)
///
/// 特性:
///   - 锁定期: 1周 ~ 4年
///   - veREY 不可转让（soulbound）
///   - 支持增加锁定量和延长锁定期
///   - veREY 是协议粘度的核心，持有量直接影响:
///     · 借贷利率折扣 (最高 50%)
///     · 挖矿加速 (最高 2.5x)
///     · 清算宽限期 (1-6 小时)
///     · 杠杆上限 (2x-20x)
///     · 期权保费折扣 (10-30%)
///     · 治理投票权
///     · 协议分红
contract VeREY is IVeREY, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    /// @notice 最短锁定期: 7 天
    uint256 public constant MIN_LOCK_DURATION = 7 days;

    /// @notice 最长锁定期: 4 年 (= 1461 天, 含闰年)
    uint256 public constant MAX_LOCK_DURATION = 4 * 365 days;

    /// @notice 计算精度
    uint256 public constant PRECISION = 1e18;

    // ============ 状态变量 ============

    /// @notice REY 代币合约引用
    IERC20 public reyToken;

    /// @notice 用户锁定信息: 地址 → LockedBalance
    mapping(address => LockedBalance) private _locks;

    /// @notice 全局总锁定 REY 数量
    uint256 private _totalLocked;

    // ============ 事件 ============

    /// @notice 新锁定创建
    event Locked(address indexed user, uint256 amount, uint256 lockEnd);

    /// @notice 追加锁定量
    event LockAmountIncreased(address indexed user, uint256 additionalAmount, uint256 newTotal);

    /// @notice 延长锁定期
    event LockExtended(address indexed user, uint256 newLockEnd);

    /// @notice 锁定到期提取
    event Withdrawn(address indexed user, uint256 amount);

    // ============ 升级预留存储空间 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化合约（代理部署时调用）
    /// @param _reyToken REY 代币地址
    /// @param _owner    合约所有者（后续应转为 TimeLock）
    function initialize(address _reyToken, address _owner) external initializer {
        __Ownable_init(_owner);

        require(_reyToken != address(0), "VeREY: invalid REY token address");
        reyToken = IERC20(_reyToken);
    }

    // ============ 写入操作 ============

    /// @inheritdoc IVeREY
    function createLock(uint256 amount, uint256 lockDuration) external override nonReentrant {
        require(amount > 0, "VeREY: amount must be > 0");
        require(lockDuration >= MIN_LOCK_DURATION, "VeREY: lock duration too short, min 7 days");
        require(lockDuration <= MAX_LOCK_DURATION, "VeREY: lock duration too long, max 4 years");
        require(_locks[msg.sender].amount == 0, "VeREY: existing lock found, use increaseLockAmount or extendLockTime");

        uint256 lockEnd = block.timestamp + lockDuration;

        _locks[msg.sender] = LockedBalance({
            amount: amount,
            end: lockEnd
        });
        _totalLocked += amount;

        reyToken.safeTransferFrom(msg.sender, address(this), amount);

        emit Locked(msg.sender, amount, lockEnd);
    }

    /// @inheritdoc IVeREY
    function increaseLockAmount(uint256 amount) external override nonReentrant {
        LockedBalance storage lock = _locks[msg.sender];
        require(lock.amount > 0, "VeREY: no existing lock");
        require(lock.end > block.timestamp, "VeREY: lock expired, please withdraw first");
        require(amount > 0, "VeREY: amount must be > 0");

        lock.amount += amount;
        _totalLocked += amount;

        reyToken.safeTransferFrom(msg.sender, address(this), amount);

        emit LockAmountIncreased(msg.sender, amount, lock.amount);
    }

    /// @inheritdoc IVeREY
    function extendLockTime(uint256 newLockDuration) external override nonReentrant {
        LockedBalance storage lock = _locks[msg.sender];
        require(lock.amount > 0, "VeREY: no existing lock");
        require(lock.end > block.timestamp, "VeREY: lock expired, please withdraw first");
        require(newLockDuration <= MAX_LOCK_DURATION, "VeREY: lock duration too long, max 4 years");

        uint256 newEnd = block.timestamp + newLockDuration;
        require(newEnd > lock.end, "VeREY: new end must be after current end");

        lock.end = newEnd;

        emit LockExtended(msg.sender, newEnd);
    }

    /// @inheritdoc IVeREY
    function withdraw() external override nonReentrant {
        LockedBalance storage lock = _locks[msg.sender];
        require(lock.amount > 0, "VeREY: no lock to withdraw");
        require(block.timestamp >= lock.end, "VeREY: lock not expired yet");

        uint256 amount = lock.amount;
        _totalLocked -= amount;

        delete _locks[msg.sender];

        reyToken.safeTransfer(msg.sender, amount);

        emit Withdrawn(msg.sender, amount);
    }

    // ============ 查询操作 ============

    /// @inheritdoc IVeREY
    /// @dev veREY 余额 = 锁定的REY数量 × (剩余锁定时间 / 最大锁定时间)
    ///      例如: 锁定 10000 REY 剩余 2 年 → veREY = 10000 * (2/4) = 5000
    function balanceOf(address account) public view override returns (uint256) {
        LockedBalance memory lock = _locks[account];

        // 无锁定或已过期 → veREY = 0
        if (lock.amount == 0 || block.timestamp >= lock.end) {
            return 0;
        }

        uint256 remainingTime = lock.end - block.timestamp;
        return (lock.amount * remainingTime) / MAX_LOCK_DURATION;
    }

    /// @inheritdoc IVeREY
    /// @dev 简化实现: 返回总锁定量。精确实现需要检查点系统(checkpoint)
    ///      用于 FeeCollector 分红分配计算
    function totalSupply() external view override returns (uint256) {
        return _totalLocked;
    }

    /// @inheritdoc IVeREY
    function locked(address account) external view override returns (LockedBalance memory) {
        return _locks[account];
    }

    /// @inheritdoc IVeREY
    function getVotingPower(address user) external view override returns (uint256) {
        return balanceOf(user);
    }

    /// @notice 获取全局总锁定 REY 数量
    /// @return 总锁定数量
    function totalLocked() external view returns (uint256) {
        return _totalLocked;
    }

    /// @notice 获取用户锁定是否已过期
    /// @param account 用户地址
    /// @return 是否已过期
    function isExpired(address account) external view returns (bool) {
        LockedBalance memory lock = _locks[account];
        if (lock.amount == 0) return true;
        return block.timestamp >= lock.end;
    }

    /// @notice 获取用户锁定剩余时间
    /// @param account 用户地址
    /// @return 剩余时间（秒），已过期返回 0
    function remainingLockTime(address account) external view returns (uint256) {
        LockedBalance memory lock = _locks[account];
        if (lock.amount == 0 || block.timestamp >= lock.end) {
            return 0;
        }
        return lock.end - block.timestamp;
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
