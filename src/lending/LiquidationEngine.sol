// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IPriceOracle.sol";
import "../interfaces/IRiskEngine.sol";
import "../interfaces/IVeREY.sol";
import "./LendingPool.sol";

/// @title LiquidationEngine - 清算引擎
/// @notice 检测不健康头寸并执行清算，支持 veREY 宽限期保护
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 清算流程:
///   1. 清算人调用 liquidate() 传入借款人、抵押资产、债务资产
///   2. 引擎验证: 健康因子 < 1 且宽限期已过
///   3. 清算人代偿部分债务（最多 50%）
///   4. 清算人获得等值抵押品 + 清算奖励
///   5. 债务和抵押品通过 LendingPool 结算
///
/// veREY 清算保护:
///   0       veREY → 立即清算
///   1,000   veREY → 1 小时宽限期
///   10,000  veREY → 3 小时宽限期
///   100,000 veREY → 6 小时宽限期
contract LiquidationEngine is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    /// @notice 单次清算最大清偿比例: 50%
    uint256 public constant MAX_LIQUIDATION_RATIO = 5000;
    uint256 public constant HEALTH_FACTOR_THRESHOLD = 1e18;

    // ============ 状态变量 ============

    LendingPool public lendingPool;
    IPriceOracle public priceOracle;
    IRiskEngine public riskEngine;
    IVeREY public veREY;

    /// @notice 用户首次进入不健康状态的时间戳: user → timestamp
    mapping(address => uint256) public unhealthySince;

    // ============ 事件 ============

    event LiquidationExecuted(
        address indexed liquidator,
        address indexed borrower,
        address debtAsset,
        address collateralAsset,
        uint256 debtCovered,
        uint256 collateralSeized
    );
    event UnhealthyDetected(address indexed borrower, uint256 healthFactor, uint256 timestamp);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() { _disableInitializers(); }

    function initialize(
        address _lendingPool,
        address _priceOracle,
        address _riskEngine,
        address _veREY,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);
        require(_lendingPool != address(0) && _priceOracle != address(0), "LiquidationEngine: ZERO_ADDRESS");
        lendingPool = LendingPool(_lendingPool);
        priceOracle = IPriceOracle(_priceOracle);
        riskEngine = IRiskEngine(_riskEngine);
        veREY = IVeREY(_veREY);
    }

    // ============ 清算操作 ============

    /// @notice 执行清算
    /// @param borrower         借款人地址
    /// @param collateralAsset  要没收的抵押资产
    /// @param debtAsset        要清偿的债务资产
    /// @param debtToCover      清偿的债务数量
    function liquidate(
        address borrower,
        address collateralAsset,
        address debtAsset,
        uint256 debtToCover
    ) external nonReentrant {
        // 1. 验证借款人头寸不健康
        uint256 hf = lendingPool.getHealthFactor(borrower);
        require(hf < HEALTH_FACTOR_THRESHOLD, "LiquidationEngine: position is healthy");

        // 2. veREY 宽限期检查
        _checkGracePeriod(borrower);

        // 3. 验证清算额度（不超过总债务的 50%）
        uint256 totalDebt = lendingPool.getUserDebt(borrower, debtAsset);
        uint256 maxCover = (totalDebt * MAX_LIQUIDATION_RATIO) / 10000;
        require(debtToCover > 0 && debtToCover <= maxCover, "LiquidationEngine: invalid debt amount");

        // 4. 清算人先 approve 债务代币给 LendingPool
        IERC20(debtAsset).safeTransferFrom(msg.sender, address(this), debtToCover);
        IERC20(debtAsset).approve(address(lendingPool), debtToCover);

        // 5. 通过 LendingPool 执行清算
        lendingPool.liquidate(borrower, collateralAsset, debtAsset, debtToCover);

        // 6. 计算获得的抵押品数量（用于事件记录）
        IRiskEngine.AssetConfig memory config = riskEngine.getAssetConfig(collateralAsset);
        uint256 debtPrice = priceOracle.getPrice(debtAsset);
        uint256 collateralPrice = priceOracle.getPrice(collateralAsset);
        uint256 collateralSeized = (debtToCover * debtPrice * (10000 + config.liquidationPenalty))
            / (collateralPrice * 10000);

        // 7. 如果清算后健康了，清除不健康时间戳
        if (lendingPool.getHealthFactor(borrower) >= HEALTH_FACTOR_THRESHOLD) {
            unhealthySince[borrower] = 0;
        }

        emit LiquidationExecuted(
            msg.sender, borrower, debtAsset, collateralAsset, debtToCover, collateralSeized
        );
    }

    /// @notice 标记借款人进入不健康状态（任何人可调用）
    function markUnhealthy(address borrower) external {
        uint256 hf = lendingPool.getHealthFactor(borrower);
        require(hf < HEALTH_FACTOR_THRESHOLD, "LiquidationEngine: position is healthy");

        if (unhealthySince[borrower] == 0) {
            unhealthySince[borrower] = block.timestamp;
            emit UnhealthyDetected(borrower, hf, block.timestamp);
        }
    }

    // ============ 查询 ============

    /// @notice 检查借款人是否可被清算（含宽限期判断）
    function canLiquidate(address borrower) external view returns (bool) {
        uint256 hf = lendingPool.getHealthFactor(borrower);
        if (hf >= HEALTH_FACTOR_THRESHOLD) return false;

        uint256 veBalance = veREY.balanceOf(borrower);
        uint256 gracePeriod = riskEngine.getGracePeriod(veBalance);

        if (gracePeriod == 0) return true;
        if (unhealthySince[borrower] == 0) return false;

        return block.timestamp >= unhealthySince[borrower] + gracePeriod;
    }

    /// @notice 获取借款人的剩余宽限期
    function getRemainingGracePeriod(address borrower) external view returns (uint256) {
        uint256 veBalance = veREY.balanceOf(borrower);
        uint256 gracePeriod = riskEngine.getGracePeriod(veBalance);

        if (gracePeriod == 0 || unhealthySince[borrower] == 0) return 0;

        uint256 elapsed = block.timestamp - unhealthySince[borrower];
        if (elapsed >= gracePeriod) return 0;
        return gracePeriod - elapsed;
    }

    // ============ 内部函数 ============

    /// @dev 验证 veREY 宽限期是否已过
    function _checkGracePeriod(address borrower) internal view {
        uint256 veBalance = veREY.balanceOf(borrower);
        uint256 gracePeriod = riskEngine.getGracePeriod(veBalance);

        if (gracePeriod > 0) {
            require(unhealthySince[borrower] > 0, "LiquidationEngine: must mark unhealthy first");
            require(
                block.timestamp >= unhealthySince[borrower] + gracePeriod,
                "LiquidationEngine: grace period not expired"
            );
        }
    }

    // ============ 升级授权 ============
    function _authorizeUpgrade(address) internal override onlyOwner {}
}
