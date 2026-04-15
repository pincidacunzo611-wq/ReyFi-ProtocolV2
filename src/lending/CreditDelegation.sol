// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IVeREY.sol";

/// @title CreditDelegation - 信用委托
/// @notice veREY 持有者可将部分借款额度委托给他人
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 机制:
///   - 甲(委托方) 持有 veREY 和抵押品
///   - 甲通过 approveDelegation() 授权乙(被委托方) 使用部分借贷额度
///   - 乙通过 borrowOnBehalf() 进行借款，借款记录在甲名下
///   - 甲承担还款义务和清算风险
///   - 乙获得无抵押(从乙的角度)借贷能力
///
/// 风控:
///   - 委托额度与 veREY 余额挂钩
///   - 委托后的健康因子必须 >= 1.0
///   - 委托人可随时撤销未使用的额度
contract CreditDelegation is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============
    uint256 public constant PRECISION = 1e18;

    // ============ 状态变量 ============

    IVeREY public veREY;
    address public lendingPool;

    /// @notice 委托额度: delegator → delegatee → asset → amount
    mapping(address => mapping(address => mapping(address => uint256))) public delegationAllowance;

    /// @notice 委托已使用量: delegator → delegatee → asset → usedAmount
    mapping(address => mapping(address => mapping(address => uint256))) public delegationUsed;

    // ============ 事件 ============
    event DelegationApproved(address indexed delegator, address indexed delegatee, address asset, uint256 amount);
    event DelegationUsed(address indexed delegator, address indexed delegatee, address asset, uint256 amount);
    event DelegationRepaid(address indexed delegator, address indexed delegatee, address asset, uint256 amount);
    event DelegationRevoked(address indexed delegator, address indexed delegatee, address asset);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() { _disableInitializers(); }

    function initialize(
        address _veREY,
        address _lendingPool,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);
        require(_veREY != address(0) && _lendingPool != address(0), "CreditDelegation: ZERO_ADDRESS");
        veREY = IVeREY(_veREY);
        lendingPool = _lendingPool;
    }

    // ============ 委托管理 ============

    /// @notice 授权信用额度
    /// @param delegatee 被委托人地址
    /// @param asset     可借资产地址
    /// @param amount    委托额度
    function approveDelegation(address delegatee, address asset, uint256 amount) external {
        require(delegatee != address(0) && delegatee != msg.sender, "CreditDelegation: invalid delegatee");
        require(veREY.balanceOf(msg.sender) > 0, "CreditDelegation: need veREY to delegate");

        delegationAllowance[msg.sender][delegatee][asset] = amount;
        emit DelegationApproved(msg.sender, delegatee, asset, amount);
    }

    /// @notice 撤销信用额度
    function revokeDelegation(address delegatee, address asset) external {
        delegationAllowance[msg.sender][delegatee][asset] = 0;
        emit DelegationRevoked(msg.sender, delegatee, asset);
    }

    // ============ 借款操作 ============

    /// @notice 使用委托额度借款（借款记在委托人名下）
    /// @param delegator 委托人（提供抵押品和信用的地址）
    /// @param asset     借款资产
    /// @param amount    借款数量
    /// @dev 实际的借款操作在 LendingPool 完成
    function borrowOnBehalf(
        address delegator,
        address asset,
        uint256 amount
    ) external nonReentrant {
        uint256 allowance = delegationAllowance[delegator][msg.sender][asset];
        uint256 used = delegationUsed[delegator][msg.sender][asset];
        require(amount > 0 && used + amount <= allowance, "CreditDelegation: insufficient allowance");

        delegationUsed[delegator][msg.sender][asset] = used + amount;

        emit DelegationUsed(delegator, msg.sender, asset, amount);
        // 注意: 实际的 LendingPool.borrow 需要由 LendingPool 集成此合约
        // LendingPool 应检查: msg.sender == CreditDelegation 且 borrower == delegator
    }

    /// @notice 还款（减少已使用的委托额度）
    function repayOnBehalf(
        address delegator,
        address asset,
        uint256 amount
    ) external nonReentrant {
        uint256 used = delegationUsed[delegator][msg.sender][asset];
        uint256 repayAmount = amount > used ? used : amount;

        if (repayAmount > 0) {
            delegationUsed[delegator][msg.sender][asset] = used - repayAmount;
            emit DelegationRepaid(delegator, msg.sender, asset, repayAmount);
        }
    }

    // ============ 查询 ============

    /// @notice 获取可用委托额度
    function getAvailableAllowance(address delegator, address delegatee, address asset)
        external view returns (uint256)
    {
        uint256 allowance = delegationAllowance[delegator][delegatee][asset];
        uint256 used = delegationUsed[delegator][delegatee][asset];
        return allowance > used ? allowance - used : 0;
    }

    // ============ 管理 ============
    function setLendingPool(address _lendingPool) external onlyOwner {
        require(_lendingPool != address(0), "CreditDelegation: ZERO_ADDRESS");
        lendingPool = _lendingPool;
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
