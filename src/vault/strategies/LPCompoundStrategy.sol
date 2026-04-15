// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "../../interfaces/IReySwap.sol";
import "../../interfaces/IReyFactory.sol";
import "../../interfaces/IReyPair.sol";

/// @title LPCompoundStrategy - LP 自动复利策略
/// @notice 将金库资产添加到 ReySwap LP 并自动复利手续费收入，适用于增长层 (Growth)
/// @dev 🔀 可替换合约 — 无状态策略
///
/// 策略逻辑:
///   1. 接收底层资产 (如 USDC)
///   2. 将一半 swap 为配对代币 (如 ETH)
///   3. 组成 LP 添加到 ReySwap
///   4. harvest 时: 收割手续费 → swap 回底层资产 → 再次添加 LP (复利)
///   5. 回收时: 移除 LP → swap 回底层资产 → 返还金库
///
/// 收益来源: ReySwap 交易手续费 (0.25% 给 LP)
/// 风险等级: ⭐⭐⭐ (中等 — 无常损失风险)
contract LPCompoundStrategy is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 状态变量 ============

    /// @notice 底层资产 (金库资产, 如 USDC)
    IERC20 public immutable underlyingAsset;
    /// @notice 配对代币 (如 WETH)
    IERC20 public immutable pairedToken;
    /// @notice 所属金库
    address public immutable vault;
    /// @notice ReySwap 路由 (用于 swap + 添加/移除 LP)
    IReySwap public immutable reySwap;
    /// @notice ReySwap 工厂 (获取 pair 地址)
    IReyFactory public immutable reyFactory;

    /// @notice LP Token 地址
    address public lpToken;

    /// @notice 累计已投入本金 (底层资产计)
    uint256 public totalDeposited;

    // ============ 事件 ============

    event Deposited(uint256 amount, uint256 lpMinted);
    event Withdrawn(uint256 amount);
    event Harvested(uint256 gain, uint256 loss);
    event Compounded(uint256 additionalLP);

    // ============ 修饰符 ============

    modifier onlyVault() {
        require(msg.sender == vault, "LPCompoundStrategy: only vault");
        _;
    }

    // ============ 构造函数 ============

    /// @param _asset       底层资产 (金库资产)
    /// @param _pairedToken 配对代币
    /// @param _vault       所属金库
    /// @param _reySwap     ReySwap 路由地址
    /// @param _reyFactory  ReySwap 工厂地址
    constructor(
        address _asset,
        address _pairedToken,
        address _vault,
        address _reySwap,
        address _reyFactory
    ) {
        require(_asset != address(0) && _pairedToken != address(0), "LPCompoundStrategy: zero address");
        require(_vault != address(0) && _reySwap != address(0) && _reyFactory != address(0),
                "LPCompoundStrategy: zero address");

        underlyingAsset = IERC20(_asset);
        pairedToken = IERC20(_pairedToken);
        vault = _vault;
        reySwap = IReySwap(_reySwap);
        reyFactory = IReyFactory(_reyFactory);

        // 获取 LP Token 地址
        lpToken = _reyFactory != address(0)
            ? IReyFactory(_reyFactory).getPair(_asset, _pairedToken)
            : address(0);

        // 预授权
        IERC20(_asset).approve(_reySwap, type(uint256).max);
        IERC20(_pairedToken).approve(_reySwap, type(uint256).max);
    }

    // ============ 策略操作 ============

    /// @notice 部署资金: 将底层资产的一半 swap 为配对代币后添加 LP
    function deploy() external onlyVault nonReentrant {
        uint256 balance = underlyingAsset.balanceOf(address(this));
        if (balance == 0) return;

        totalDeposited += balance;

        // 将一半 swap 为配对代币
        uint256 halfAmount = balance / 2;
        uint256 pairedAmount = reySwap.swap(
            address(underlyingAsset),
            address(pairedToken),
            halfAmount,
            0, // 简化: 不设最小输出 (生产环境应使用预言机计算滑点保护)
            address(this)
        );

        // 添加 LP
        uint256 remainingAsset = balance - halfAmount;
        reySwap.addLiquidity(
            address(underlyingAsset),
            address(pairedToken),
            remainingAsset,
            pairedAmount,
            0, 0, // 简化: 不设最小量
            address(this),
            block.timestamp + 600
        );

        uint256 lpBalance = IERC20(lpToken).balanceOf(address(this));
        emit Deposited(balance, lpBalance);
    }

    /// @notice 回收资金: 移除 LP → swap 回底层资产 → 返还金库
    /// @param amount 需要返还的底层资产数量
    /// @return actualAmount 实际返还数量
    function withdraw(uint256 amount) external onlyVault nonReentrant returns (uint256 actualAmount) {
        // 先检查闲置底层资产
        uint256 idle = underlyingAsset.balanceOf(address(this));
        if (idle >= amount) {
            underlyingAsset.safeTransfer(vault, amount);
            if (totalDeposited >= amount) totalDeposited -= amount;
            else totalDeposited = 0;
            return amount;
        }

        // 需要从 LP 中提取
        uint256 totalLPBalance = IERC20(lpToken).balanceOf(address(this));
        if (totalLPBalance == 0) {
            // 没有 LP, 返还闲置余额
            if (idle > 0) underlyingAsset.safeTransfer(vault, idle);
            if (totalDeposited >= idle) totalDeposited -= idle;
            else totalDeposited = 0;
            return idle;
        }

        // 估算需要移除的 LP 比例
        uint256 totalValue = _estimateTotalValue();
        uint256 lpToRemove = totalLPBalance;
        if (totalValue > 0 && amount < totalValue) {
            lpToRemove = (totalLPBalance * amount) / totalValue;
            if (lpToRemove > totalLPBalance) lpToRemove = totalLPBalance;
        }

        // 授权 LP 给 ReySwap
        IERC20(lpToken).approve(address(reySwap), lpToRemove);

        // 移除 LP
        (uint256 amountA, uint256 amountB) = reySwap.removeLiquidity(
            address(underlyingAsset),
            address(pairedToken),
            lpToRemove,
            0, 0,
            address(this),
            block.timestamp + 600
        );

        // 将配对代币 swap 回底层资产
        if (amountB > 0) {
            reySwap.swap(
                address(pairedToken),
                address(underlyingAsset),
                amountB,
                0,
                address(this)
            );
        }

        actualAmount = underlyingAsset.balanceOf(address(this));
        if (actualAmount > amount) actualAmount = amount;

        if (totalDeposited >= actualAmount) totalDeposited -= actualAmount;
        else totalDeposited = 0;

        underlyingAsset.safeTransfer(vault, actualAmount);
        emit Withdrawn(actualAmount);
    }

    /// @notice 收割: 计算 LP 增值收益并复利
    /// @return gain 收益 (底层资产计)
    /// @return loss 亏损
    function harvest() external nonReentrant returns (uint256 gain, uint256 loss) {
        uint256 currentValue = _estimateTotalValue();

        if (currentValue > totalDeposited) {
            gain = currentValue - totalDeposited;
        } else if (currentValue < totalDeposited) {
            loss = totalDeposited - currentValue;
        }

        // 复利: 将闲置的底层资产重新部署为 LP
        uint256 idle = underlyingAsset.balanceOf(address(this));
        if (idle > 0) {
            uint256 halfAmount = idle / 2;
            if (halfAmount > 0) {
                uint256 pairedAmount = reySwap.swap(
                    address(underlyingAsset),
                    address(pairedToken),
                    halfAmount,
                    0,
                    address(this)
                );

                uint256 remainingAsset = idle - halfAmount;
                if (remainingAsset > 0 && pairedAmount > 0) {
                    reySwap.addLiquidity(
                        address(underlyingAsset),
                        address(pairedToken),
                        remainingAsset,
                        pairedAmount,
                        0, 0,
                        address(this),
                        block.timestamp + 600
                    );
                }

                uint256 lpBalance = IERC20(lpToken).balanceOf(address(this));
                emit Compounded(lpBalance);
            }
        }

        // 更新基准
        totalDeposited = _estimateTotalValue();

        emit Harvested(gain, loss);
    }

    // ============ 查询 ============

    /// @notice 策略当前管理的总资产 (底层资产估算值)
    function totalAssets() external view returns (uint256) {
        return _estimateTotalValue();
    }

    /// @notice 策略名称
    function name() external pure returns (string memory) {
        return "ReyFi LP Compound Strategy";
    }

    // ============ 内部函数 ============

    /// @dev 估算策略总资产价值 (底层资产计)
    ///      = LP 中底层资产份额 + LP 中配对代币份额 (以底层资产计价) + 闲置余额
    function _estimateTotalValue() internal view returns (uint256) {
        uint256 idle = underlyingAsset.balanceOf(address(this));
        uint256 lpBalance = IERC20(lpToken).balanceOf(address(this));

        if (lpBalance == 0) return idle;

        // 获取 LP 池子储备量
        (uint256 reserveA, uint256 reserveB) = reySwap.getReserves(
            address(underlyingAsset),
            address(pairedToken)
        );

        uint256 totalLPSupply = IERC20(lpToken).totalSupply();
        if (totalLPSupply == 0) return idle;

        // 本策略在池中的份额
        uint256 shareA = (lpBalance * reserveA) / totalLPSupply;
        uint256 shareB = (lpBalance * reserveB) / totalLPSupply;

        // 将配对代币估算为底层资产
        // 简化: reserveA / reserveB 作为价格
        uint256 shareBInAsset = 0;
        if (reserveB > 0) {
            shareBInAsset = (shareB * reserveA) / reserveB;
        }

        return idle + shareA + shareBInAsset;
    }
}
