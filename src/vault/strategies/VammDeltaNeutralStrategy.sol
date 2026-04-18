// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "../../interfaces/IReyVamm.sol";
import "../../interfaces/IPriceOracle.sol";
import "../../leverage/VammLeverage.sol";

/// @title VammDeltaNeutralStrategy - VAMM Delta 中性策略
/// @notice 将金库资产部署到 VammLeverage 做市(多空对冲)赚取资金费率收入
/// @dev 🔀 可替换合约 — 无状态策略，部署新版本后在 StrategyManager 中替换
///
/// ━━━━ 策略逻辑 ━━━━
///
///   核心思路: 利用 VAMM 资金费率套利
///   当 VAMM 标记价格偏离指数价格时,
///   一方向另一方支付资金费率.
///   策略自动选择"被支付"的方向:
///
///   markPrice > indexPrice → 做空 (空头收取资金费)
///   markPrice < indexPrice → 做多 (多头收取资金费)
///
///   策略作为金库的一种收益来源:
///   ┌─────────┐    分配资金     ┌───────────────────────┐
///   │ BaseVault│ ───────────→  │ VammDeltaNeutralStrategy│
///   │ (金库)  │ ←───────────  │  (VAMM 策略)           │
///   └─────────┘    回收+收益    └───────────┬───────────┘
///                                          │
///                              存入保证金    │  赚取资金费率
///                                          ▼
///                              ┌───────────────────────┐
///                              │    VammLeverage        │
///                              │  (虚拟 AMM 杠杆合约)   │
///                              └───────────────────────┘
///
/// 收益来源: 资金费率收入 (当多空不平衡时, "少数方"被支付)
/// 风险等级: ⭐⭐⭐ (中等 — 有清算风险, 但低杠杆降低风险)
///
/// 适用于: Growth 层或 Aggressive 层金库
contract VammDeltaNeutralStrategy is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    uint256 public constant PRICE_PRECISION = 1e8;

    /// @notice 策略使用的杠杆倍数 (保守 2x)
    uint256 public constant STRATEGY_LEVERAGE = 2e18;

    // ============ 状态变量 ============

    /// @notice 底层保证金资产 (如 USDC)
    IERC20 public immutable underlyingAsset;
    /// @notice 所属金库
    address public immutable vault;
    /// @notice VammLeverage 合约引用
    VammLeverage public immutable vammLeverage;
    /// @notice 价格预言机
    IPriceOracle public immutable priceOracle;
    /// @notice 交易的目标市场 (如 WETH 地址)
    address public immutable targetMarket;

    /// @notice 当前持有的头寸 ID (0 = 无头寸)
    uint256 public currentPositionId;
    /// @notice 累计已投入的本金量 (用于计算收益)
    uint256 public totalDeposited;
    /// @notice 策略是否已部署
    bool public isDeployed;

    // ============ 事件 ============

    event Deposited(uint256 amount, uint256 positionId, IReyVamm.Side side);
    event Withdrawn(uint256 amount);
    event Harvested(uint256 gain, uint256 loss);
    event PositionRebalanced(
        uint256 oldPositionId,
        uint256 newPositionId,
        IReyVamm.Side newSide
    );

    // ============ 修饰符 ============

    modifier onlyVault() {
        require(msg.sender == vault, "VammDeltaNeutralStrategy: only vault");
        _;
    }

    // ============ 构造函数 ============

    /// @param _asset        保证金资产 (如 USDC)
    /// @param _vault        所属金库地址
    /// @param _vammLeverage VammLeverage 合约地址
    /// @param _priceOracle  价格预言机地址
    /// @param _targetMarket 交易的市场标的 (如 WETH 地址)
    constructor(
        address _asset,
        address _vault,
        address _vammLeverage,
        address _priceOracle,
        address _targetMarket
    ) {
        require(
            _asset != address(0) &&
                _vault != address(0) &&
                _vammLeverage != address(0) &&
                _priceOracle != address(0) &&
                _targetMarket != address(0),
            "VammDeltaNeutralStrategy: zero address"
        );

        underlyingAsset = IERC20(_asset);
        vault = _vault;
        vammLeverage = VammLeverage(_vammLeverage);
        priceOracle = IPriceOracle(_priceOracle);
        targetMarket = _targetMarket;

        // 预授权 VammLeverage 无限 approve
        IERC20(_asset).approve(_vammLeverage, type(uint256).max);
    }

    // ============ 策略操作 ============

    /// @notice 部署资金: 判断市场方向后在 VAMM 中开仓
    /// @dev 由金库 allocateToStrategy 后调用
    ///
    ///   决策逻辑:
    ///     1. 获取 VAMM 市场数据 (markPrice, indexPrice)
    ///     2. markPrice > indexPrice → 做空 (收取正资金费率)
    ///     3. markPrice <= indexPrice → 做多 (收取负资金费率)
    ///     4. 使用保守的 2x 杠杆开仓
    function deploy() external onlyVault nonReentrant {
        uint256 balance = underlyingAsset.balanceOf(address(this));
        if (balance == 0) return;

        // 如果已有头寸, 追加保证金
        if (currentPositionId != 0 && isDeployed) {
            vammLeverage.addMargin(currentPositionId, balance);
            totalDeposited += balance;
            return;
        }

        totalDeposited += balance;

        // 判断开仓方向
        IReyVamm.Side side = _determineOptimalSide();

        // 在 VAMM 中开仓
        currentPositionId = vammLeverage.openPosition(
            targetMarket,
            address(underlyingAsset),
            balance,
            side,
            STRATEGY_LEVERAGE
        );

        isDeployed = true;

        emit Deposited(balance, currentPositionId, side);
    }

    /// @notice 回收资金: 平仓并返还金库
    /// @param amount 需要返还的数量
    /// @return actualAmount 实际返还数量
    function withdraw(
        uint256 amount
    ) external onlyVault nonReentrant returns (uint256 actualAmount) {
        // 先检查闲置资金
        uint256 idle = underlyingAsset.balanceOf(address(this));
        if (idle >= amount) {
            underlyingAsset.safeTransfer(vault, amount);
            if (totalDeposited >= amount) totalDeposited -= amount;
            else totalDeposited = 0;
            return amount;
        }

        // 平仓取回资金
        if (currentPositionId != 0 && isDeployed) {
            vammLeverage.closePosition(currentPositionId);
            currentPositionId = 0;
            isDeployed = false;
        }

        // 返还资金
        actualAmount = underlyingAsset.balanceOf(address(this));
        if (actualAmount > amount) actualAmount = amount;

        if (totalDeposited >= actualAmount) totalDeposited -= actualAmount;
        else totalDeposited = 0;

        underlyingAsset.safeTransfer(vault, actualAmount);
        emit Withdrawn(actualAmount);
    }

    /// @notice 收割收益
    /// @dev 检查头寸当前价值是否超过 totalDeposited
    /// @return gain 收益
    /// @return loss 亏损
    function harvest()
        external
        nonReentrant
        returns (uint256 gain, uint256 loss)
    {
        uint256 currentValue = _estimateCurrentValue();

        if (currentValue > totalDeposited) {
            gain = currentValue - totalDeposited;
        } else if (currentValue < totalDeposited) {
            loss = totalDeposited - currentValue;
        }

        emit Harvested(gain, loss);
    }

    /// @notice 再平衡: 如果市场方向变化, 平仓后反向开仓
    /// @dev 当资金费率方向发生逆转时, 策略需要切换方向以继续收取费率
    function rebalance() external onlyVault nonReentrant {
        if (currentPositionId == 0 || !isDeployed) return;

        IReyVamm.Side optimalSide = _determineOptimalSide();
        IReyVamm.VammPosition memory pos = vammLeverage.getPosition(
            currentPositionId
        );

        // 如果当前方向已经是最优方向, 无需操作
        if (pos.side == optimalSide) return;

        // 平仓
        uint256 oldPosId = currentPositionId;
        vammLeverage.closePosition(currentPositionId);

        // 用回收的资金反向开仓
        uint256 balance = underlyingAsset.balanceOf(address(this));
        if (balance > 0) {
            currentPositionId = vammLeverage.openPosition(
                targetMarket,
                address(underlyingAsset),
                balance,
                optimalSide,
                STRATEGY_LEVERAGE
            );
            totalDeposited = balance;
        } else {
            currentPositionId = 0;
            isDeployed = false;
            totalDeposited = 0;
        }

        emit PositionRebalanced(oldPosId, currentPositionId, optimalSide);
    }

    // ============ 查询 ============

    /// @notice 策略当前管理的总资产
    function totalAssets() external view returns (uint256) {
        return _estimateCurrentValue();
    }

    /// @notice 策略名称
    function name() external pure returns (string memory) {
        return "ReyFi VAMM Delta-Neutral Strategy";
    }

    /// @notice 当前持仓方向
    function currentSide() external view returns (IReyVamm.Side) {
        if (currentPositionId == 0) return IReyVamm.Side.Long; // 默认
        IReyVamm.VammPosition memory pos = vammLeverage.getPosition(
            currentPositionId
        );
        return pos.side;
    }

    /// @notice 当前未实现盈亏
    function unrealisedPnL() external view returns (int256) {
        if (currentPositionId == 0) return 0;
        return vammLeverage.getUnrealisedPnL(currentPositionId);
    }

    // ============ 内部函数 ============

    /// @dev 判断最优开仓方向 (选择收取资金费率的一方)
    ///
    /// 逻辑:
    ///   markPrice > indexPrice → 资金费率为正 → 多头付费, 空头收费
    ///   → 策略选择: 做空 (收取资金费)
    ///
    ///   markPrice <= indexPrice → 资金费率为负 → 空头付费, 多头收费
    ///   → 策略选择: 做多 (收取资金费)
    function _determineOptimalSide() internal view returns (IReyVamm.Side) {
        IReyVamm.VammMarket memory mkt = vammLeverage.getMarket(targetMarket);

        if (mkt.markPrice > mkt.indexPrice) {
            // 做多过多, 空头收费 → 策略做空
            return IReyVamm.Side.Short;
        } else {
            // 做空过多或平衡, 多头收费 → 策略做多
            return IReyVamm.Side.Long;
        }
    }

    /// @dev 估算策略当前总价值
    function _estimateCurrentValue() internal view returns (uint256) {
        uint256 idle = underlyingAsset.balanceOf(address(this));

        if (currentPositionId == 0 || !isDeployed) {
            return idle;
        }

        IReyVamm.VammPosition memory pos = vammLeverage.getPosition(
            currentPositionId
        );
        if (pos.status != IReyVamm.VammPositionStatus.Open) {
            return idle;
        }

        // 头寸价值 = 保证金 + 未实现盈亏
        int256 pnl = vammLeverage.getUnrealisedPnL(currentPositionId);
        int256 positionValue = int256(pos.margin) + pnl;

        if (positionValue > 0) {
            return idle + uint256(positionValue);
        }
        return idle;
    }
}
