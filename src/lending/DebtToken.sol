// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

/// @title DebtToken - 债务代币
/// @notice 追踪用户借款余额，不可转让
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 机制:
///   - 借款时 LendingPool 铸造 DebtToken
///   - 还款时 LendingPool 销毁 DebtToken
///   - 余额通过借款指数 (borrowIndex) 自动增长以反映利息
///   - 不可转让（soulbound debt）
///
/// 余额计算:
///   scaledBalance = 用户的"份额"（在创建时标准化的借款数量）
///   actualBalance = scaledBalance × currentBorrowIndex / userBorrowIndex
contract DebtToken is UUPSUpgradeable, OwnableUpgradeable {
    // ============ 状态变量 ============

    string public name;
    string public symbol;
    uint8 public constant decimals = 18;

    address public lendingPool;
    address public underlying;

    /// @notice 用户的标准化债务份额: user → scaledBalance
    mapping(address => uint256) private _scaledBalances;
    /// @notice 用户借款时的借款指数: user → borrowIndex
    mapping(address => uint256) private _userBorrowIndex;
    /// @notice 总标准化债务份额
    uint256 private _totalScaledBalance;

    // ============ 事件 ============
    event Mint(address indexed account, uint256 amount, uint256 scaledAmount, uint256 borrowIndex);
    event Burn(address indexed account, uint256 amount, uint256 scaledAmount, uint256 borrowIndex);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 修饰符 ============
    modifier onlyLendingPool() {
        require(msg.sender == lendingPool, "DebtToken: caller is not LendingPool");
        _;
    }

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        string memory _name,
        string memory _symbol,
        address _underlying,
        address _lendingPool,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(_lendingPool != address(0), "DebtToken: invalid lending pool");
        name = _name;
        symbol = _symbol;
        underlying = _underlying;
        lendingPool = _lendingPool;
    }

    // ============ Mint / Burn ============

    /// @notice 铸造债务代币（借款时调用）
    /// @param account      借款人地址
    /// @param amount       借款数量（底层资产单位）
    /// @param borrowIndex  当前借款指数 (1e18 精度)
    function mint(address account, uint256 amount, uint256 borrowIndex) external onlyLendingPool {
        require(borrowIndex > 0, "DebtToken: invalid borrow index");
        // 标准化: scaledAmount = amount * 1e18 / borrowIndex
        uint256 scaledAmount = (amount * 1e18) / borrowIndex;

        _scaledBalances[account] += scaledAmount;
        _userBorrowIndex[account] = borrowIndex;
        _totalScaledBalance += scaledAmount;

        emit Mint(account, amount, scaledAmount, borrowIndex);
    }

    /// @notice 销毁债务代币（还款时调用）
    /// @param account      借款人地址
    /// @param amount       还款数量（底层资产单位）
    /// @param borrowIndex  当前借款指数 (1e18 精度)
    function burn(address account, uint256 amount, uint256 borrowIndex) external onlyLendingPool {
        require(borrowIndex > 0, "DebtToken: invalid borrow index");
        uint256 scaledAmount = (amount * 1e18) / borrowIndex;

        uint256 scaledBalance = _scaledBalances[account];
        // 如果还完了，清零（处理精度问题）
        if (scaledAmount >= scaledBalance) {
            _totalScaledBalance -= scaledBalance;
            _scaledBalances[account] = 0;
        } else {
            _scaledBalances[account] -= scaledAmount;
            _totalScaledBalance -= scaledAmount;
        }

        emit Burn(account, amount, scaledAmount, borrowIndex);
    }

    // ============ 查询 ============

    /// @notice 获取用户当前债务余额（含利息）
    /// @param account      用户地址
    /// @param borrowIndex  当前借款指数
    /// @return 当前债务（底层资产单位）
    function balanceOf(address account, uint256 borrowIndex) external view returns (uint256) {
        if (_scaledBalances[account] == 0) return 0;
        return (_scaledBalances[account] * borrowIndex) / 1e18;
    }

    /// @notice 获取用户标准化债务份额
    function scaledBalanceOf(address account) external view returns (uint256) {
        return _scaledBalances[account];
    }

    /// @notice 获取总标准化债务
    function totalScaledBalance() external view returns (uint256) {
        return _totalScaledBalance;
    }

    /// @notice 获取总债务（含利息）
    function totalDebt(uint256 borrowIndex) external view returns (uint256) {
        return (_totalScaledBalance * borrowIndex) / 1e18;
    }

    /// @notice 获取用户的借款指数
    function getUserBorrowIndex(address account) external view returns (uint256) {
        return _userBorrowIndex[account];
    }

    // ============ 禁止转让 ============
    // DebtToken 是 soulbound 的，不实现 ERC20 transfer

    // ============ 管理 ============
    function setLendingPool(address _lendingPool) external onlyOwner {
        require(_lendingPool != address(0), "DebtToken: invalid lending pool");
        lendingPool = _lendingPool;
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
