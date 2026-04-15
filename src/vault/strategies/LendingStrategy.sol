// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "../../interfaces/IReyLend.sol";

/// @title LendingStrategy - 借贷生息策略
/// @notice 将金库资产存入 ReyLend 生息，适用于稳健层 (Stable)
/// @dev 🔀 可替换合约 — 无状态策略，部署新版本后在 StrategyManager 中替换
///
/// 策略逻辑:
///   1. 金库分配资金 → 本合约
///   2. 本合约将资金存入 ReyLend → 获得 rToken
///   3. harvest 时: 检查 rToken 兑换率增长 → 计算收益 → 汇报给金库
///   4. 回收时: 从 ReyLend 提取 → 将底层资产返还金库
///
/// 收益来源: ReyLend 借贷利率产生的利息收入
/// 风险等级: ⭐ (最低 — 受 ReyLend 安全性保护)
contract LendingStrategy is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 状态变量 ============

    /// @notice 底层资产
    IERC20 public immutable underlyingAsset;
    /// @notice 所属金库
    address public immutable vault;
    /// @notice ReyLend 借贷池
    IReyLend public immutable lendingPool;
    /// @notice rToken 地址 (存入 ReyLend 后获得)
    address public rToken;

    /// @notice 累计已投入的本金量 (用于计算收益)
    uint256 public totalDeposited;

    // ============ 事件 ============

    event Deposited(uint256 amount);
    event Withdrawn(uint256 amount);
    event Harvested(uint256 gain, uint256 loss);

    // ============ 修饰符 ============

    modifier onlyVault() {
        require(msg.sender == vault, "LendingStrategy: only vault");
        _;
    }

    // ============ 构造函数 ============

    /// @param _asset       底层资产地址
    /// @param _vault       所属金库地址
    /// @param _lendingPool ReyLend 借贷池地址
    constructor(address _asset, address _vault, address _lendingPool) {
        require(_asset != address(0) && _vault != address(0) && _lendingPool != address(0),
                "LendingStrategy: zero address");

        underlyingAsset = IERC20(_asset);
        vault = _vault;
        lendingPool = IReyLend(_lendingPool);

        // 获取对应的 rToken 地址
        rToken = lendingPool.getRToken(_asset);

        // 预授权 ReyLend 无限 approve (策略合约是短生命周期)
        IERC20(_asset).approve(_lendingPool, type(uint256).max);
    }

    // ============ 策略操作 ============

    /// @notice 接收金库分配的资金后自动存入 ReyLend
    /// @dev 由金库 allocateToStrategy 调用，资金已转入本合约
    ///      需在收到资金后手动调用 deploy，或在 harvest 中自动部署闲置资金
    function deploy() external onlyVault nonReentrant {
        uint256 balance = underlyingAsset.balanceOf(address(this));
        if (balance > 0) {
            lendingPool.deposit(address(underlyingAsset), balance, address(this));
            totalDeposited += balance;
            emit Deposited(balance);
        }
    }

    /// @notice 从 ReyLend 提取资金返还给金库
    /// @param amount 提取数量
    /// @return actualAmount 实际提取数量
    function withdraw(uint256 amount) external onlyVault nonReentrant returns (uint256 actualAmount) {
        // 先检查本合约有无闲置的底层资产
        uint256 idle = underlyingAsset.balanceOf(address(this));
        if (idle >= amount) {
            underlyingAsset.safeTransfer(vault, amount);
            return amount;
        }

        // 不够 → 从 ReyLend 提取
        uint256 toWithdraw = amount - idle;
        lendingPool.withdraw(address(underlyingAsset), toWithdraw, address(this));

        actualAmount = underlyingAsset.balanceOf(address(this));
        if (actualAmount > amount) actualAmount = amount;

        if (totalDeposited >= actualAmount) {
            totalDeposited -= actualAmount;
        } else {
            totalDeposited = 0;
        }

        underlyingAsset.safeTransfer(vault, actualAmount);
        emit Withdrawn(actualAmount);
    }

    /// @notice 收割收益
    /// @dev 检查当前持有 rToken 对应的底层资产是否超过 totalDeposited
    /// @return gain 收益
    /// @return loss 亏损
    function harvest() external nonReentrant returns (uint256 gain, uint256 loss) {
        // 先将闲置资金部署
        uint256 idle = underlyingAsset.balanceOf(address(this));
        if (idle > 0) {
            lendingPool.deposit(address(underlyingAsset), idle, address(this));
            totalDeposited += idle;
        }

        // 计算当前在 ReyLend 中的总价值
        uint256 currentValue = lendingPool.getUserDeposit(address(this), address(underlyingAsset));
        // 加上合约闲置 (此时应为 0，因为刚部署了)
        currentValue += underlyingAsset.balanceOf(address(this));

        if (currentValue > totalDeposited) {
            gain = currentValue - totalDeposited;
            totalDeposited = currentValue; // 更新基准
        } else if (currentValue < totalDeposited) {
            loss = totalDeposited - currentValue;
            totalDeposited = currentValue;
        }

        emit Harvested(gain, loss);
    }

    // ============ 查询 ============

    /// @notice 策略当前管理的总资产 (底层资产计)
    function totalAssets() external view returns (uint256) {
        uint256 inLend = lendingPool.getUserDeposit(address(this), address(underlyingAsset));
        uint256 idle = underlyingAsset.balanceOf(address(this));
        return inLend + idle;
    }

    /// @notice 策略名称
    function name() external pure returns (string memory) {
        return "ReyFi Lending Strategy";
    }
}
