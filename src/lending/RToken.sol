// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

/// @title RToken - 生息代币
/// @notice 存入 ReyLend 获得 rToken (如 rETH, rUSDC)
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// rToken 是协议中的"一等公民"，可以:
///   ✅ 作为 ReySwap 的流动性
///   ✅ 作为 ReyFutures 的保证金 (生息保证金!)
///   ✅ 存入 ReyVault 自动复利
///   ✅ 作为 ReyBonds 的底层资产
///
/// 经济模型 (Compound cToken 风格):
///   exchangeRate = (totalCash + totalBorrows - totalReserves) / totalSupply
///   用户存入 underlying → 按 exchangeRate 铸造 rToken
///   随着借贷利息累积，exchangeRate 逐渐上升
///   用户赎回时获得更多 underlying
contract RToken is ERC20Upgradeable, UUPSUpgradeable, OwnableUpgradeable {
    // ============ 状态变量 ============

    /// @notice LendingPool 地址（唯一有权 mint/burn 的地址）
    address public lendingPool;

    /// @notice 底层资产地址
    address public underlying;

    // ============ 事件 ============
    event LendingPoolSet(address indexed lendingPool);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 修饰符 ============
    modifier onlyLendingPool() {
        require(msg.sender == lendingPool, "RToken: caller is not LendingPool");
        _;
    }

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化 rToken
    /// @param _name       代币名称 (如 "ReyFi ETH")
    /// @param _symbol     代币符号 (如 "rETH")
    /// @param _underlying 底层资产地址
    /// @param _lendingPool LendingPool 合约地址
    /// @param _owner      管理员地址
    function initialize(
        string memory _name,
        string memory _symbol,
        address _underlying,
        address _lendingPool,
        address _owner
    ) external initializer {
        __ERC20_init(_name, _symbol);
        __Ownable_init(_owner);

        require(_underlying != address(0), "RToken: invalid underlying");
        require(_lendingPool != address(0), "RToken: invalid lending pool");

        underlying = _underlying;
        lendingPool = _lendingPool;
    }

    // ============ Mint / Burn (仅 LendingPool 可调用) ============

    /// @notice 铸造 rToken 给用户
    /// @param account 接收地址
    /// @param amount  铸造数量 (rToken 单位)
    function mint(address account, uint256 amount) external onlyLendingPool {
        _mint(account, amount);
    }

    /// @notice 销毁用户的 rToken
    /// @param account 销毁来源地址
    /// @param amount  销毁数量 (rToken 单位)
    function burn(address account, uint256 amount) external onlyLendingPool {
        _burn(account, amount);
    }

    // ============ 管理 ============

    /// @notice 更新 LendingPool 地址（仅 owner）
    function setLendingPool(address _lendingPool) external onlyOwner {
        require(_lendingPool != address(0), "RToken: invalid lending pool");
        lendingPool = _lendingPool;
        emit LendingPoolSet(_lendingPool);
    }

    // ============ 升级授权 ============
    function _authorizeUpgrade(address) internal override onlyOwner {}
}
