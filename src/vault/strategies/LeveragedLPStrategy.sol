// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "../../interfaces/IReySwap.sol";
import "../../interfaces/IReyLend.sol";
import "../../interfaces/IReyFactory.sol";

/// @title LeveragedLPStrategy - 杠杆 LP 策略
/// @notice 通过循环借贷实现杠杆 LP，适用于激进层 (Aggressive)
/// @dev 🔀 可替换合约 — 无状态策略
///
/// 策略逻辑 (实现 3x 杠杆 LP):
///   1. 接收底层资产 (如 ETH)
///   2. 存入 ReyLend → 获得 rToken
///   3. 用 rToken 作为抵押物 → 借出配对资产 (如 USDC)
///   4. 将借出的资产 + 部分底层资产 → 组成 LP
///   5. LP Token 存入 ReyLend 作为额外抵押物
///   6. 循环步骤 3-5 直到达到目标杠杆
///
///   回收时反向操作:
///   移除 LP → 还款 → 取回抵押物 → 返还金库
///
/// 收益来源: 杠杆放大的交易手续费 + 借贷利差
/// 风险等级: ⭐⭐⭐⭐⭐ (最高 — 无常损失 × 杠杆 + 清算风险)
contract LeveragedLPStrategy is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    /// @notice 默认目标杠杆 2x → 2e18
    uint256 public constant DEFAULT_LEVERAGE = 2e18;
    /// @notice 最大循环次数 (防止 gas 超限)
    uint256 public constant MAX_LOOPS = 5;

    // ============ 状态变量 ============

    /// @notice 底层资产 (金库资产)
    IERC20 public immutable underlyingAsset;
    /// @notice 借款资产 (配对代币)
    IERC20 public immutable borrowAsset;
    /// @notice 所属金库
    address public immutable vault;
    /// @notice ReySwap 路由
    IReySwap public immutable reySwap;
    /// @notice ReySwap 工厂
    IReyFactory public immutable reyFactory;
    /// @notice ReyLend 借贷池
    IReyLend public immutable lendingPool;

    /// @notice LP Token 地址
    address public lpToken;
    /// @notice 目标杠杆倍数 (1e18 精度)
    uint256 public targetLeverage;

    /// @notice 累计投入的本金 (底层资产计)
    uint256 public totalDeposited;
    /// @notice 当前总借款量
    uint256 public totalBorrowed;
    /// @notice 当前循环次数
    uint256 public currentLoops;

    // ============ 事件 ============

    event Deposited(uint256 amount, uint256 leveragedAmount);
    event Withdrawn(uint256 amount);
    event Harvested(uint256 gain, uint256 loss);
    event LeverageAdjusted(uint256 oldLeverage, uint256 newLeverage);
    event LoopExecuted(
        uint256 loopIndex,
        uint256 depositedAmount,
        uint256 borrowedAmount
    );

    // ============ 修饰符 ============

    modifier onlyVault() {
        require(msg.sender == vault, "LeveragedLPStrategy: only vault");
        _;
    }

    // ============ 构造函数 ============

    /// @param _asset        底层资产 (金库资产)
    /// @param _borrowAsset  借款资产
    /// @param _vault        所属金库
    /// @param _reySwap      ReySwap 路由
    /// @param _reyFactory   ReySwap 工厂
    /// @param _lendingPool  ReyLend 借贷池
    constructor(
        address _asset,
        address _borrowAsset,
        address _vault,
        address _reySwap,
        address _reyFactory,
        address _lendingPool
    ) {
        require(
            _asset != address(0) &&
                _borrowAsset != address(0) &&
                _vault != address(0),
            "LeveragedLPStrategy: zero address"
        );
        require(
            _reySwap != address(0) &&
                _reyFactory != address(0) &&
                _lendingPool != address(0),
            "LeveragedLPStrategy: zero address"
        );

        underlyingAsset = IERC20(_asset);
        borrowAsset = IERC20(_borrowAsset);
        vault = _vault;
        reySwap = IReySwap(_reySwap);
        reyFactory = IReyFactory(_reyFactory);
        lendingPool = IReyLend(_lendingPool);

        lpToken = IReyFactory(_reyFactory).getPair(_asset, _borrowAsset);
        targetLeverage = DEFAULT_LEVERAGE;

        // 预授权
        IERC20(_asset).approve(_lendingPool, type(uint256).max);
        IERC20(_asset).approve(_reySwap, type(uint256).max);
        IERC20(_borrowAsset).approve(_lendingPool, type(uint256).max);
        IERC20(_borrowAsset).approve(_reySwap, type(uint256).max);
        if (lpToken != address(0)) {
            IERC20(lpToken).approve(_lendingPool, type(uint256).max);
            IERC20(lpToken).approve(_reySwap, type(uint256).max);
        }
    }

    // ============ 策略操作 ============

    /// @notice 部署资金: 循环借贷创建杠杆 LP 头寸
    /// @dev 循环: 存入抵押 → 借出 → 组LP → LP作抵押 → 再借 → ...
    function deploy() external onlyVault nonReentrant {
        uint256 initialBalance = underlyingAsset.balanceOf(address(this));
        if (initialBalance == 0) return;

        totalDeposited += initialBalance;

        // Step 1: 存入全部底层资产到 ReyLend 作为抵押物
        lendingPool.deposit(
            address(underlyingAsset),
            initialBalance,
            address(this)
        );

        // Step 2: 循环借贷
        uint256 loops = _calculateLoops();
        for (uint256 i = 0; i < loops; i++) {
            // 借出配对资产
            uint256 borrowAmount = _calculateBorrowAmount(i);
            if (borrowAmount == 0) break;

            lendingPool.borrow(
                address(borrowAsset),
                borrowAmount,
                address(this)
            );
            totalBorrowed += borrowAmount;

            // 将部分底层资产取出与借款组成 LP
            // 注: 这里简化为只用借款的一半 swap 回底层资产
            uint256 halfBorrow = borrowAmount / 2;
            uint256 swappedAsset = reySwap.swap(
                address(borrowAsset),
                address(underlyingAsset),
                halfBorrow,
                0,
                address(this)
            );

            // 添加 LP
            uint256 remainingBorrow = borrowAmount - halfBorrow;
            reySwap.addLiquidity(
                address(underlyingAsset),
                address(borrowAsset),
                swappedAsset,
                remainingBorrow,
                0,
                0,
                address(this),
                block.timestamp + 600
            );

            // 将 LP Token 存入 ReyLend 作为额外抵押物，增加下一轮借贷能力
            uint256 lpReceived = IERC20(lpToken).balanceOf(address(this));
            if (lpReceived > 0) {
                lendingPool.deposit(lpToken, lpReceived, address(this));
            }

            emit LoopExecuted(i, swappedAsset, remainingBorrow);
        }

        currentLoops = loops;
        uint256 leveragedAmount = _estimateTotalValue();
        emit Deposited(initialBalance, leveragedAmount);
    }

    /// @notice 回收资金: 反向去杠杆
    /// @param amount 需要返还的底层资产数量
    /// @return actualAmount 实际返还数量
    function withdraw(
        uint256 amount
    ) external onlyVault nonReentrant returns (uint256 actualAmount) {
        // 反向去杠杆: 移除 LP → 还款 → 取回抵押物
        _deleverage();

        // 取出所有底层资产
        actualAmount = underlyingAsset.balanceOf(address(this));
        if (actualAmount > amount) actualAmount = amount;

        if (totalDeposited >= actualAmount) totalDeposited -= actualAmount;
        else totalDeposited = 0;

        underlyingAsset.safeTransfer(vault, actualAmount);
        emit Withdrawn(actualAmount);
    }

    /// @notice 收割: 计算收益
    /// @return gain 收益
    /// @return loss 亏损
    function harvest()
        external
        nonReentrant
        returns (uint256 gain, uint256 loss)
    {
        uint256 currentValue = _estimateTotalValue();

        if (currentValue > totalDeposited) {
            gain = currentValue - totalDeposited;
        } else if (currentValue < totalDeposited) {
            loss = totalDeposited - currentValue;
        }

        // 不自动重新部署，仅报告收益
        // 重新部署需要 vault 显式调用 deploy

        emit Harvested(gain, loss);
    }

    // ============ 管理 ============

    /// @notice 调整目标杠杆倍数 (仅 vault 可调用)
    function setTargetLeverage(uint256 _newLeverage) external onlyVault {
        require(
            _newLeverage >= PRECISION && _newLeverage <= 5 * PRECISION,
            "LeveragedLPStrategy: leverage out of range [1x, 5x]"
        );
        uint256 oldLeverage = targetLeverage;
        targetLeverage = _newLeverage;
        emit LeverageAdjusted(oldLeverage, _newLeverage);
    }

    // ============ 查询 ============

    /// @notice 策略管理的总资产估值
    function totalAssets() external view returns (uint256) {
        return _estimateTotalValue();
    }

    /// @notice 策略名称
    function name() external pure returns (string memory) {
        return "ReyFi Leveraged LP Strategy";
    }

    /// @notice 当前健康因子
    function healthFactor() external view returns (uint256) {
        return lendingPool.getHealthFactor(address(this));
    }

    // ============ 内部函数 ============

    /// @dev 计算需要的循环次数
    function _calculateLoops() internal view returns (uint256) {
        // targetLeverage = 2e18 → 1 loop; 3e18 → 2 loops; etc.
        uint256 loops = (targetLeverage / PRECISION);
        if (loops > 0) loops -= 1; // 初始存入算 1x
        return loops > MAX_LOOPS ? MAX_LOOPS : loops;
    }

    /// @dev 计算第 i 轮循环的借款量
    ///      基于 ReyLend 中实际抵押品价值动态计算可借额度
    ///      每轮基于当前总抵押品 × LTV (60%) 再减去已借款
    function _calculateBorrowAmount(
        uint256 /* loopIndex */
    ) internal view returns (uint256) {
        // 查询 ReyLend 中底层资产的抵押品
        uint256 collateralUnderlying = lendingPool.getUserDeposit(
            address(this),
            address(underlyingAsset)
        );
        // 查询 ReyLend 中 LP Token 的抵押品
        uint256 collateralLP = lendingPool.getUserDeposit(
            address(this),
            lpToken
        );
        // LP 抵押品折算为底层资产价值 (简化: 按储备比例估算)
        uint256 lpValueInAsset = _estimateLPValueFor(collateralLP);

        // 总抵押品价值
        uint256 totalCollateral = collateralUnderlying + lpValueInAsset;

        // 可借额度 = 总抵押品 × LTV(60%) - 已借款(底层资产计价)
        uint256 maxBorrow = (totalCollateral * 60) / 100;
        uint256 currentDebtValue = _estimateDebtValue();

        if (maxBorrow <= currentDebtValue) return 0;
        uint256 available = maxBorrow - currentDebtValue;

        // 保守系数 80%，留安全边际防止接近清算线
        return (available * 80) / 100;
    }

    /// @dev 反向去杠杆
    function _deleverage() internal {
        // 1. 从 ReyLend 取回 LP 抵押物
        uint256 lpInLend = lendingPool.getUserDeposit(
            address(this),
            lpToken
        );
        if (lpInLend > 0) {
            lendingPool.withdraw(lpToken, lpInLend, address(this));
        }

        // 2. 移除所有 LP
        uint256 lpBalance = IERC20(lpToken).balanceOf(address(this));
        if (lpBalance > 0) {
            IERC20(lpToken).approve(address(reySwap), lpBalance);
            reySwap.removeLiquidity(
                address(underlyingAsset),
                address(borrowAsset),
                lpBalance,
                0,
                0,
                address(this),
                block.timestamp + 600
            );
        }

        // 3. 将所有配对代币 swap 回底层资产 (用于还款)
        uint256 borrowBalance = borrowAsset.balanceOf(address(this));

        // 4. 还款
        if (totalBorrowed > 0 && borrowBalance > 0) {
            uint256 repayAmount = borrowBalance > totalBorrowed
                ? totalBorrowed
                : borrowBalance;
            lendingPool.repay(address(borrowAsset), repayAmount, address(this));
            totalBorrowed = totalBorrowed > repayAmount
                ? totalBorrowed - repayAmount
                : 0;
        }

        // 5. 如果还有剩余配对代币，swap 回底层资产
        uint256 remainingBorrow = borrowAsset.balanceOf(address(this));
        if (remainingBorrow > 0) {
            reySwap.swap(
                address(borrowAsset),
                address(underlyingAsset),
                remainingBorrow,
                0,
                address(this)
            );
        }

        // 6. 从 ReyLend 取回底层资产抵押物
        uint256 depositsInLend = lendingPool.getUserDeposit(
            address(this),
            address(underlyingAsset)
        );
        if (depositsInLend > 0) {
            lendingPool.withdraw(
                address(underlyingAsset),
                depositsInLend,
                address(this)
            );
        }

        currentLoops = 0;
    }

    /// @dev 估算总资产价值 (底层资产计)
    ///      = ReyLend 底层抵押物 + ReyLend LP 抵押物价值 + 自持 LP 价值 + 闲置余额 - 总借款
    function _estimateTotalValue() internal view returns (uint256) {
        uint256 idle = underlyingAsset.balanceOf(address(this));

        // ReyLend 中的底层资产存款
        uint256 inLend = lendingPool.getUserDeposit(
            address(this),
            address(underlyingAsset)
        );

        // 自持 LP 价值 (底层资产计)
        uint256 selfLPValue = _estimateLPValue();

        // ReyLend 中的 LP 抵押物价值 (底层资产计)
        uint256 lpInLend = lendingPool.getUserDeposit(
            address(this),
            lpToken
        );
        uint256 lendLPValue = _estimateLPValueFor(lpInLend);

        // 总借款 (底层资产计价)
        uint256 debtValue = _estimateDebtValue();

        uint256 grossValue = idle + inLend + selfLPValue + lendLPValue;
        return grossValue > debtValue ? grossValue - debtValue : 0;
    }

    /// @dev 估算自持 LP 持仓价值 (底层资产计)
    function _estimateLPValue() internal view returns (uint256) {
        uint256 lpBalance = IERC20(lpToken).balanceOf(address(this));
        return _estimateLPValueFor(lpBalance);
    }

    /// @dev 估算指定数量 LP Token 的价值 (底层资产计)
    /// @param lpAmount LP Token 数量
    function _estimateLPValueFor(uint256 lpAmount) internal view returns (uint256) {
        if (lpAmount == 0) return 0;

        (uint256 reserveA, uint256 reserveB) = reySwap.getReserves(
            address(underlyingAsset),
            address(borrowAsset)
        );

        uint256 totalLP = IERC20(lpToken).totalSupply();
        if (totalLP == 0) return 0;

        uint256 shareA = (lpAmount * reserveA) / totalLP;
        uint256 shareB = (lpAmount * reserveB) / totalLP;

        // 将 shareB 按 reserveA/reserveB 价格转换为底层资产
        uint256 shareBInAsset = 0;
        if (reserveB > 0) {
            shareBInAsset = (shareB * reserveA) / reserveB;
        }

        return shareA + shareBInAsset;
    }

    /// @dev 估算债务价值 (底层资产计)
    function _estimateDebtValue() internal view returns (uint256) {
        uint256 debt = lendingPool.getUserDebt(
            address(this),
            address(borrowAsset)
        );
        if (debt == 0) return 0;

        // 使用 ReySwap 储备量作为价格参考
        (uint256 reserveA, uint256 reserveB) = reySwap.getReserves(
            address(underlyingAsset),
            address(borrowAsset)
        );

        if (reserveB == 0) return 0;
        return (debt * reserveA) / reserveB;
    }
}
