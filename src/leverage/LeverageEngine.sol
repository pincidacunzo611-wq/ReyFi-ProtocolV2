// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IReyLeverage.sol";
import "../interfaces/IReyLend.sol";
import "../interfaces/IReySwap.sol";
import "../interfaces/IReyFactory.sol";
import "../interfaces/IPriceOracle.sol";
import "../interfaces/IVeREY.sol";
import "./LeverageTiers.sol";
import "./PositionManager.sol";

/// @title LeverageEngine - 杠杆引擎
/// @notice 统一杠杆入口，路由 + 执行杠杆借贷和杠杆 LP 操作
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 核心流程 — 杠杆借贷 (LeveragedLending):
///   1. 用户存入本金 (如 10 ETH)
///   2. 存入 ReyLend 作为抵押 → 获得 rToken
///   3. 借出资产 (如 USDC)
///   4. 将借出的 USDC swap 为 ETH → 再存入 ReyLend
///   5. 循环步骤 3-4，直到达到目标杠杆 (如 3x)
///   最终: 用户有效持有 30 ETH 的杠杆头寸
///
/// 核心流程 — 杠杆 LP (LeveragedLP):
///   1. 用户存入本金
///   2. 存入 ReyLend → 借出配对资产
///   3. 本金 + 借的资产 → 组成 LP
///   4. LP Token 作为抵押 → 再借 → 再 LP
///   5. 循环，实现 LP 头寸的杠杆化
///
/// veREY 等级限制:
///   通过 LeverageTiers 检查用户 veREY 余额决定最大杠杆
///   0 veREY → 2x | 1,000 → 5x | 10,000 → 10x | 100,000 → 20x
contract LeverageEngine is IReyLeverage, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    /// @notice 最大循环次数 (防止 gas 超限)
    uint256 public constant MAX_LOOPS = 10;

    // ============ 状态变量 ============

    /// @notice 头寸管理器
    PositionManager public positionManager;
    /// @notice 等级管理
    LeverageTiers public leverageTiers;
    /// @notice ReyLend 借贷池
    IReyLend public lendingPool;
    /// @notice ReySwap 路由
    IReySwap public reySwap;
    /// @notice ReySwap 工厂
    IReyFactory public reyFactory;
    /// @notice 价格预言机
    IPriceOracle public priceOracle;
    /// @notice veREY 合约
    IVeREY public veREY;

    /// @notice 头寸 ID → 详细执行数据
    mapping(uint256 => LeverageExecData) public execData;

    /// @notice 杠杆执行中间数据
    struct LeverageExecData {
        uint256 totalCollateralDeposited; // 总存入抵押物
        uint256 totalBorrowed;            // 总借款量
        uint256 loops;                     // 执行循环次数
    }

    // ============ 事件 ============

    event PositionOpened(
        uint256 indexed positionId,
        address indexed user,
        PositionType posType,
        address collateral,
        address debt,
        uint256 principal,
        uint256 leveragedAmount,
        uint256 leverage
    );
    event PositionClosedEvent(uint256 indexed positionId, address indexed user, uint256 returnAmount);
    event MarginAdded(uint256 indexed positionId, uint256 additionalAmount);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化杠杆引擎
    function initialize(
        address _positionManager,
        address _leverageTiers,
        address _lendingPool,
        address _reySwap,
        address _reyFactory,
        address _priceOracle,
        address _veREY,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(
            _positionManager != address(0) && _leverageTiers != address(0) &&
            _lendingPool != address(0) && _reySwap != address(0) &&
            _reyFactory != address(0) && _priceOracle != address(0) &&
            _veREY != address(0),
            "LeverageEngine: zero address"
        );

        positionManager = PositionManager(_positionManager);
        leverageTiers = LeverageTiers(_leverageTiers);
        lendingPool = IReyLend(_lendingPool);
        reySwap = IReySwap(_reySwap);
        reyFactory = IReyFactory(_reyFactory);
        priceOracle = IPriceOracle(_priceOracle);
        veREY = IVeREY(_veREY);
    }

    // ============ 杠杆操作 ============

    /// @inheritdoc IReyLeverage
    /// @dev 执行流程:
    ///   1. 检查 veREY 等级 → 验证杠杆倍数
    ///   2. 转入用户本金
    ///   3. 根据头寸类型执行杠杆循环
    ///   4. 创建头寸记录
    function openPosition(
        PositionType posType,
        address collateral,
        address debt,
        uint256 amount,
        uint256 leverage
    ) external override nonReentrant returns (uint256 positionId) {
        // 1. 验证参数
        require(amount > 0, "LeverageEngine: zero amount");
        require(leverage >= PRECISION, "LeverageEngine: leverage must be >= 1x");
        require(collateral != address(0) && debt != address(0), "LeverageEngine: zero address");
        require(collateral != debt, "LeverageEngine: same token");

        // 2. 检查 veREY 等级
        uint256 maxLeverage = leverageTiers.getMaxLeverage(msg.sender);
        require(leverage <= maxLeverage,
            "LeverageEngine: leverage exceeds veREY tier limit");

        // 3. 转入用户本金
        IERC20(collateral).safeTransferFrom(msg.sender, address(this), amount);

        // 4. 授权
        _ensureApprovals(collateral, debt);

        // 5. 执行杠杆
        uint256 leveragedAmount;
        if (posType == PositionType.LeveragedLending) {
            leveragedAmount = _executeLeveragedLending(collateral, debt, amount, leverage);
        } else {
            leveragedAmount = _executeLeveragedLP(collateral, debt, amount, leverage);
        }

        // 6. 创建头寸记录
        positionId = positionManager.createPosition(
            msg.sender,
            posType,
            collateral,
            debt,
            amount,
            leveragedAmount,
            leverage
        );

        emit PositionOpened(
            positionId, msg.sender, posType,
            collateral, debt, amount, leveragedAmount, leverage
        );
    }

    /// @inheritdoc IReyLeverage
    /// @dev 反向去杠杆: 取回抵押 → 还款 → 移除 LP → 返还用户
    function closePosition(uint256 positionId) external override nonReentrant returns (uint256 returnAmount) {
        IReyLeverage.Position memory pos = positionManager.getPosition(positionId);
        require(pos.isActive, "LeverageEngine: position not active");
        require(pos.owner == msg.sender, "LeverageEngine: not position owner");

        // 执行去杠杆
        if (pos.posType == PositionType.LeveragedLending) {
            returnAmount = _closeLeveragedLending(positionId, pos);
        } else {
            returnAmount = _closeLeveragedLP(positionId, pos);
        }

        // 更新头寸状态
        positionManager.closePosition(positionId, returnAmount);

        // 返还资产给用户
        if (returnAmount > 0) {
            IERC20(pos.collateral).safeTransfer(msg.sender, returnAmount);
        }

        emit PositionClosedEvent(positionId, msg.sender, returnAmount);
    }

    /// @notice 追加保证金 (降低杠杆, 远离清算线)
    /// @param positionId 头寸 ID
    /// @param amount     追加数量
    function addMargin(uint256 positionId, uint256 amount) external nonReentrant {
        IReyLeverage.Position memory pos = positionManager.getPosition(positionId);
        require(pos.isActive, "LeverageEngine: position not active");
        require(pos.owner == msg.sender, "LeverageEngine: not position owner");
        require(amount > 0, "LeverageEngine: zero amount");

        // 转入追加保证金
        IERC20(pos.collateral).safeTransferFrom(msg.sender, address(this), amount);

        // 存入 ReyLend 增加抵押
        IERC20(pos.collateral).approve(address(lendingPool), amount);
        lendingPool.deposit(pos.collateral, amount, address(this));

        // 更新头寸
        positionManager.addMargin(positionId, amount);

        emit MarginAdded(positionId, amount);
    }

    // ============ 查询 ============

    /// @inheritdoc IReyLeverage
    function getPosition(uint256 positionId) external view override returns (Position memory) {
        return positionManager.getPosition(positionId);
    }

    /// @inheritdoc IReyLeverage
    function getUserPositions(address user) external view override returns (uint256[] memory) {
        return positionManager.getUserPositions(user);
    }

    /// @inheritdoc IReyLeverage
    function getMaxLeverage(address user) external view override returns (uint256) {
        return leverageTiers.getMaxLeverage(user);
    }

    /// @notice 获取头寸的执行数据
    function getExecData(uint256 positionId) external view returns (LeverageExecData memory) {
        return execData[positionId];
    }

    // ============ 内部: 杠杆借贷 ============

    /// @dev 杠杆借贷执行
    ///   循环: 存入抵押 → 借出 → swap 为抵押物 → 再存 → 再借 → ...
    function _executeLeveragedLending(
        address collateral,
        address debt,
        uint256 amount,
        uint256 leverage
    ) internal returns (uint256 totalCollateral) {
        totalCollateral = amount;
        uint256 totalBorrow = 0;

        // Step 1: 存入全部初始本金
        lendingPool.deposit(collateral, amount, address(this));

        // Step 2: 计算需要的循环次数
        // 目标总量 = amount × leverage / PRECISION
        uint256 targetTotal = (amount * leverage) / PRECISION;
        uint256 remaining = targetTotal - amount;

        for (uint256 i = 0; i < MAX_LOOPS && remaining > 0; i++) {
            // 估算可借量 (简化: 当前抵押品的 60%)
            uint256 collateralPrice = priceOracle.getPrice(collateral);
            uint256 debtPrice = priceOracle.getPrice(debt);

            uint256 borrowValueUSD = (remaining * collateralPrice) / 1e8;
            uint256 borrowAmount = (borrowValueUSD * 1e8) / debtPrice;

            // 限制实际借款量 (安全边际)
            borrowAmount = (borrowAmount * 80) / 100; // 80% 安全系数

            if (borrowAmount == 0) break;

            // 借出
            lendingPool.borrow(debt, borrowAmount, address(this));
            totalBorrow += borrowAmount;

            // swap 为抵押物
            uint256 obtained = reySwap.swap(
                debt, collateral, borrowAmount, 0, address(this)
            );

            // 再存入
            lendingPool.deposit(collateral, obtained, address(this));
            totalCollateral += obtained;

            remaining = remaining > obtained ? remaining - obtained : 0;
        }

        // 缓存执行数据 (将在 positionManager.createPosition 后存储)
        // 使用 nextPositionId 预测
        uint256 nextPosId = positionManager.nextPositionId();
        execData[nextPosId] = LeverageExecData({
            totalCollateralDeposited: totalCollateral,
            totalBorrowed: totalBorrow,
            loops: MAX_LOOPS // 简化
        });
    }

    /// @dev 关闭杠杆借贷
    function _closeLeveragedLending(
        uint256 positionId,
        IReyLeverage.Position memory pos
    ) internal returns (uint256 returnAmount) {
        LeverageExecData memory ed = execData[positionId];

        // 1. 获取当前债务
        uint256 currentDebt = lendingPool.getUserDebt(address(this), pos.debt);

        // 2. 从 ReyLend 取出部分抵押物 → swap 为债务代币 → 还款
        if (currentDebt > 0) {
            // 先取出足够多的抵押物
            uint256 toWithdraw = (ed.totalCollateralDeposited * currentDebt)
                / (ed.totalCollateralDeposited > 0 ? ed.totalCollateralDeposited : 1);
            // 安全边际
            toWithdraw = (toWithdraw * 120) / 100;
            if (toWithdraw > ed.totalCollateralDeposited) {
                toWithdraw = ed.totalCollateralDeposited;
            }

            lendingPool.withdraw(pos.collateral, toWithdraw, address(this));

            // swap 为债务代币
            uint256 swapped = reySwap.swap(
                pos.collateral, pos.debt, toWithdraw, 0, address(this)
            );

            // 还款
            uint256 repayAmount = swapped > currentDebt ? currentDebt : swapped;
            IERC20(pos.debt).approve(address(lendingPool), repayAmount);
            lendingPool.repay(pos.debt, repayAmount, address(this));

            // 如果还有剩余债务代币，swap 回抵押物
            uint256 excessDebt = IERC20(pos.debt).balanceOf(address(this));
            if (excessDebt > 0) {
                reySwap.swap(pos.debt, pos.collateral, excessDebt, 0, address(this));
            }
        }

        // 3. 取出剩余全部抵押物
        uint256 remainingDeposit = lendingPool.getUserDeposit(address(this), pos.collateral);
        if (remainingDeposit > 0) {
            lendingPool.withdraw(pos.collateral, remainingDeposit, address(this));
        }

        returnAmount = IERC20(pos.collateral).balanceOf(address(this));
    }

    // ============ 内部: 杠杆 LP ============

    /// @dev 杠杆 LP 执行
    function _executeLeveragedLP(
        address collateral,
        address debt,
        uint256 amount,
        uint256 leverage
    ) internal returns (uint256 totalLPValue) {
        uint256 totalBorrow = 0;

        // Step 1: 存入部分作为抵押
        uint256 depositAmount = amount / 2;
        lendingPool.deposit(collateral, depositAmount, address(this));

        // Step 2: 借出配对资产
        uint256 borrowAmount = _calculateBorrowForLP(depositAmount, collateral, debt);
        if (borrowAmount > 0) {
            lendingPool.borrow(debt, borrowAmount, address(this));
            totalBorrow += borrowAmount;
        }

        // Step 3: 组成 LP
        uint256 lpCollateralAmount = amount - depositAmount;
        reySwap.addLiquidity(
            collateral, debt,
            lpCollateralAmount, borrowAmount,
            0, 0,
            address(this),
            block.timestamp + 600
        );

        // 循环杠杆 (如果需要更高杠杆)
        uint256 loops = (leverage / PRECISION);
        if (loops > 1) loops -= 1;
        if (loops > MAX_LOOPS) loops = MAX_LOOPS;

        address lpToken = reyFactory.getPair(collateral, debt);

        for (uint256 i = 1; i < loops; i++) {
            uint256 lpBalance = IERC20(lpToken).balanceOf(address(this));
            if (lpBalance == 0) break;

            // LP Token 作为抵押 (需要 ReyLend 支持 LP Token 作为抵押物)
            // 简化: 直接借出更多
            uint256 additionalBorrow = (borrowAmount * 60) / 100; // 每轮递减
            if (additionalBorrow == 0) break;

            borrowAmount = additionalBorrow;
            lendingPool.borrow(debt, additionalBorrow, address(this));
            totalBorrow += additionalBorrow;

            // swap 一半为抵押物
            uint256 halfBorrow = additionalBorrow / 2;
            uint256 swapped = reySwap.swap(debt, collateral, halfBorrow, 0, address(this));

            // 再组 LP
            uint256 remainBorrow = additionalBorrow - halfBorrow;
            reySwap.addLiquidity(
                collateral, debt,
                swapped, remainBorrow,
                0, 0,
                address(this),
                block.timestamp + 600
            );
        }

        // 计算总 LP 价值
        totalLPValue = _estimateLPValue(collateral, debt);

        uint256 nextPosId = positionManager.nextPositionId();
        execData[nextPosId] = LeverageExecData({
            totalCollateralDeposited: depositAmount,
            totalBorrowed: totalBorrow,
            loops: loops
        });
    }

    /// @dev 关闭杠杆 LP
    function _closeLeveragedLP(
        uint256 positionId,
        IReyLeverage.Position memory pos
    ) internal returns (uint256 returnAmount) {
        address lpToken = reyFactory.getPair(pos.collateral, pos.debt);

        // 1. 移除所有 LP
        uint256 lpBalance = IERC20(lpToken).balanceOf(address(this));
        if (lpBalance > 0) {
            IERC20(lpToken).approve(address(reySwap), lpBalance);
            reySwap.removeLiquidity(
                pos.collateral, pos.debt,
                lpBalance,
                0, 0,
                address(this),
                block.timestamp + 600
            );
        }

        // 2. 将所有债务代币还款
        uint256 currentDebt = lendingPool.getUserDebt(address(this), pos.debt);
        uint256 debtBalance = IERC20(pos.debt).balanceOf(address(this));

        if (currentDebt > 0) {
            if (debtBalance < currentDebt) {
                // 需要 swap 部分抵押物为债务代币
                uint256 needed = currentDebt - debtBalance;
                // 估算需要多少抵押物
                uint256 collateralPrice = priceOracle.getPrice(pos.collateral);
                uint256 debtPrice = priceOracle.getPrice(pos.debt);
                uint256 collateralNeeded = (needed * debtPrice * 105) / (collateralPrice * 100); // 5% buffer

                uint256 availableCollateral = IERC20(pos.collateral).balanceOf(address(this));
                if (collateralNeeded > availableCollateral) collateralNeeded = availableCollateral;

                if (collateralNeeded > 0) {
                    reySwap.swap(pos.collateral, pos.debt, collateralNeeded, 0, address(this));
                }
            }

            debtBalance = IERC20(pos.debt).balanceOf(address(this));
            uint256 repayAmount = debtBalance > currentDebt ? currentDebt : debtBalance;
            if (repayAmount > 0) {
                IERC20(pos.debt).approve(address(lendingPool), repayAmount);
                lendingPool.repay(pos.debt, repayAmount, address(this));
            }
        }

        // 3. 取出 ReyLend 中的抵押物
        uint256 depositsInLend = lendingPool.getUserDeposit(address(this), pos.collateral);
        if (depositsInLend > 0) {
            lendingPool.withdraw(pos.collateral, depositsInLend, address(this));
        }

        // 4. 将剩余的债务代币 swap 回抵押物
        uint256 remainingDebt = IERC20(pos.debt).balanceOf(address(this));
        if (remainingDebt > 0) {
            reySwap.swap(pos.debt, pos.collateral, remainingDebt, 0, address(this));
        }

        returnAmount = IERC20(pos.collateral).balanceOf(address(this));
    }

    // ============ 内部辅助 ============

    /// @dev 确保对 ReyLend 和 ReySwap 的授权
    function _ensureApprovals(address collateral, address debt) internal {
        IERC20(collateral).approve(address(lendingPool), type(uint256).max);
        IERC20(collateral).approve(address(reySwap), type(uint256).max);
        IERC20(debt).approve(address(lendingPool), type(uint256).max);
        IERC20(debt).approve(address(reySwap), type(uint256).max);
    }

    /// @dev 计算 LP 所需借款量
    function _calculateBorrowForLP(
        uint256 collateralAmount,
        address collateral,
        address debt
    ) internal view returns (uint256) {
        uint256 collateralPrice = priceOracle.getPrice(collateral);
        uint256 debtPrice = priceOracle.getPrice(debt);

        if (debtPrice == 0) return 0;

        // 借与存入抵押品等值的债务代币 (大约)
        return (collateralAmount * collateralPrice) / debtPrice;
    }

    /// @dev 估算 LP 持仓总价值
    function _estimateLPValue(address collateral, address debt) internal view returns (uint256) {
        address lpToken = reyFactory.getPair(collateral, debt);
        uint256 lpBalance = IERC20(lpToken).balanceOf(address(this));
        if (lpBalance == 0) return 0;

        (uint256 reserveA, uint256 reserveB) = reySwap.getReserves(collateral, debt);
        uint256 totalLP = IERC20(lpToken).totalSupply();
        if (totalLP == 0) return 0;

        uint256 shareA = (lpBalance * reserveA) / totalLP;
        uint256 shareB = (lpBalance * reserveB) / totalLP;

        uint256 priceA = priceOracle.getPrice(collateral);
        uint256 priceB = priceOracle.getPrice(debt);

        return (shareA * priceA + shareB * priceB) / 1e8;
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
