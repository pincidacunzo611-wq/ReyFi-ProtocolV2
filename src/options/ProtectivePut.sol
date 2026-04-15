// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IReyOptions.sol";
import "../interfaces/IReyLend.sol";
import "../interfaces/IPriceOracle.sol";
import "../interfaces/IVeREY.sol";
import "./OptionsMarket.sol";

/// @title ProtectivePut - 保护性看跌集成
/// @notice 自动为 ReyLend 借款人推荐并购买保护性看跌期权
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 核心功能 — 保护性看跌 (Protective Put):
///   当用户在 ReyLend 建立抵押物借款仓位时:
///   1. 系统计算清算价格 P_liq
///   2. 自动推荐: 行权价 = P_liq × 1.1 的看跌期权
///   3. 如果用户购买, 健康因子计算给予 bonus
///
/// 这是 ReyOptions 与 ReyLend 的核心联动:
///   - 期权保护使借贷更安全
///   - 鼓励用户同时使用借贷和期权模块
///   - 增强粘度: 用户依赖保护性看跌, 不愿迁移
///
/// 流程:
///   1. 用户在 ReyLend 借款时, 可选调用 buyProtectivePut()
///   2. ProtectivePut 计算最优行权价 (清算价 × 1.1)
///   3. 通过 OptionsMarket 购买 Put 期权
///   4. 记录保护关系: 借款头寸 ↔ 看跌期权
///   5. ReyLend 可查询用户是否有保护, 给予健康因子 bonus
contract ProtectivePut is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    uint256 public constant PRICE_PRECISION = 1e8;
    uint256 public constant BASIS_POINTS = 10_000;

    /// @notice 保护性看跌的行权价 = 清算价 × PROTECTION_BUFFER
    /// @dev 110% of liquidation price → 给予 10% 安全边际
    uint256 public constant PROTECTION_BUFFER = 11_000; // 110% (基点)

    /// @notice 拥有保护性看跌时的健康因子 bonus (5%)
    uint256 public constant HEALTH_FACTOR_BONUS = 500; // 5% (基点)

    /// @notice 默认保护期限 (30天)
    uint256 public constant DEFAULT_PROTECTION_DURATION = 30 days;

    // ============ 数据结构 ============

    /// @notice 保护头寸: 借款头寸 ↔ 看跌期权的关联
    struct ProtectionPosition {
        address user;               // 用户地址
        address collateralAsset;    // 抵押资产
        address debtAsset;          // 债务资产
        uint256 protectedAmount;    // 受保护的抵押量
        uint256 strikePrice;        // 看跌行权价
        uint256 optionId;           // 关联的期权 ID (OptionsMarket)
        uint256 expiry;             // 保护到期
        bool isActive;              // 是否有效
    }

    // ============ 状态变量 ============

    /// @notice OptionsMarket 引用
    OptionsMarket public optionsMarket;
    /// @notice ReyLend 引用
    IReyLend public lendingPool;
    /// @notice PriceOracle 引用
    IPriceOracle public priceOracle;
    /// @notice veREY 引用
    IVeREY public veREY;

    /// @notice 保护头寸 ID 计数器
    uint256 public nextProtectionId;

    /// @notice 保护头寸 ID → ProtectionPosition
    mapping(uint256 => ProtectionPosition) public protections;

    /// @notice 用户 → 保护头寸 ID 列表
    mapping(address => uint256[]) public userProtections;

    /// @notice 用户 + 抵押资产 → 是否有活跃保护
    mapping(address => mapping(address => bool)) public hasActiveProtection;

    // ============ 事件 ============

    event ProtectivePutBought(
        uint256 indexed protectionId,
        address indexed user,
        address collateralAsset,
        address debtAsset,
        uint256 protectedAmount,
        uint256 strikePrice,
        uint256 optionId,
        uint256 premium
    );
    event ProtectionExpired(uint256 indexed protectionId);
    event ProtectionExercised(uint256 indexed protectionId, uint256 payout);
    event RecommendedPut(
        address indexed user,
        address collateralAsset,
        uint256 liquidationPrice,
        uint256 recommendedStrike,
        uint256 estimatedPremium
    );

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化保护性看跌模块
    /// @param _optionsMarket  期权市场合约地址
    /// @param _lendingPool    ReyLend 借贷池地址
    /// @param _priceOracle    价格预言机地址
    /// @param _veREY          veREY 合约地址
    /// @param _owner          合约所有者
    function initialize(
        address _optionsMarket,
        address _lendingPool,
        address _priceOracle,
        address _veREY,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(
            _optionsMarket != address(0) && _lendingPool != address(0) &&
            _priceOracle != address(0) && _veREY != address(0),
            "ProtectivePut: zero address"
        );

        optionsMarket = OptionsMarket(_optionsMarket);
        lendingPool = IReyLend(_lendingPool);
        priceOracle = IPriceOracle(_priceOracle);
        veREY = IVeREY(_veREY);

        nextProtectionId = 1;
    }

    // ============ 保护操作 ============

    /// @notice 购买保护性看跌期权
    /// @dev 流程:
    ///   1. 计算用户在 ReyLend 的清算价格
    ///   2. 推荐行权价 = 清算价 × 1.1 (10% 安全边际)
    ///   3. 通过 OptionsMarket 购买 Put 期权
    ///   4. 记录保护关系
    /// @param collateralAsset 抵押资产 (如 WETH)
    /// @param debtAsset       债务资产 (如 USDC)
    /// @param protectedAmount 需保护的抵押数量
    /// @param duration        保护期限 (秒), 0 = 使用默认 30 天
    /// @return protectionId   保护头寸 ID
    /// @return premium        支付的权利金
    function buyProtectivePut(
        address collateralAsset,
        address debtAsset,
        uint256 protectedAmount,
        uint256 duration
    ) external nonReentrant returns (uint256 protectionId, uint256 premium) {
        require(protectedAmount > 0, "ProtectivePut: zero amount");
        require(collateralAsset != address(0) && debtAsset != address(0), "ProtectivePut: zero address");

        // 1. 验证用户在 ReyLend 有借款头寸
        uint256 userDebt = lendingPool.getUserDebt(msg.sender, debtAsset);
        require(userDebt > 0, "ProtectivePut: no debt position");

        // 2. 计算清算价格和推荐行权价
        uint256 liquidationPrice = _estimateLiquidationPrice(msg.sender, collateralAsset, debtAsset);
        uint256 strikePrice = (liquidationPrice * PROTECTION_BUFFER) / BASIS_POINTS;

        // 3. 确定到期时间
        uint256 protectionDuration = duration > 0 ? duration : DEFAULT_PROTECTION_DURATION;
        uint256 expiry = block.timestamp + protectionDuration;

        // 4. 用户需先 approve 计价资产给本合约
        // 通过 OptionsMarket 购买 Put 期权
        // 先计算权利金用于 approve
        uint256 spotPrice = priceOracle.getPrice(collateralAsset);
        IReyOptions.OptionPool memory pool = optionsMarket.getPool(collateralAsset, debtAsset);
        uint256 iv = pool.isActive ? pool.impliedVolatility : 0.5e18;
        uint256 veREYBal = veREY.balanceOf(msg.sender);

        OptionsPricing pricingModel = optionsMarket.pricingModel();
        premium = pricingModel.calculatePremium(
            false, // Put
            spotPrice,
            strikePrice,
            protectionDuration,
            iv,
            protectedAmount,
            veREYBal
        );

        // 额外的协议手续费
        uint256 feeRate = optionsMarket.protocolFeeRate();
        uint256 totalCost = premium + (premium * feeRate) / BASIS_POINTS;

        // 从用户转入计价资产
        IERC20(debtAsset).safeTransferFrom(msg.sender, address(this), totalCost);
        IERC20(debtAsset).approve(address(optionsMarket), totalCost);

        // 5. 通过 OptionsMarket 购买 Put
        uint256 optionId;
        (optionId, premium) = optionsMarket.buyOption(
            IReyOptions.OptionType.Put,
            collateralAsset,
            debtAsset,
            strikePrice,
            expiry,
            protectedAmount
        );

        // 6. 记录保护头寸
        protectionId = nextProtectionId++;
        protections[protectionId] = ProtectionPosition({
            user: msg.sender,
            collateralAsset: collateralAsset,
            debtAsset: debtAsset,
            protectedAmount: protectedAmount,
            strikePrice: strikePrice,
            optionId: optionId,
            expiry: expiry,
            isActive: true
        });

        userProtections[msg.sender].push(protectionId);
        hasActiveProtection[msg.sender][collateralAsset] = true;

        emit ProtectivePutBought(
            protectionId, msg.sender, collateralAsset, debtAsset,
            protectedAmount, strikePrice, optionId, premium
        );
    }

    /// @notice 获取推荐的保护性看跌参数 (仅查询, 不执行)
    /// @param user            用户地址
    /// @param collateralAsset 抵押资产
    /// @param debtAsset       债务资产
    /// @param protectedAmount 需保护的数量
    /// @return recommendedStrike 推荐行权价
    /// @return estimatedPremium  预估权利金
    /// @return liquidationPrice  清算价格
    function getRecommendation(
        address user,
        address collateralAsset,
        address debtAsset,
        uint256 protectedAmount
    ) external view returns (
        uint256 recommendedStrike,
        uint256 estimatedPremium,
        uint256 liquidationPrice
    ) {
        liquidationPrice = _estimateLiquidationPrice(user, collateralAsset, debtAsset);
        recommendedStrike = (liquidationPrice * PROTECTION_BUFFER) / BASIS_POINTS;

        uint256 spotPrice = priceOracle.getPrice(collateralAsset);
        IReyOptions.OptionPool memory pool = optionsMarket.getPool(collateralAsset, debtAsset);
        uint256 iv = pool.isActive ? pool.impliedVolatility : 0.5e18;
        uint256 veREYBal = veREY.balanceOf(user);

        OptionsPricing pricingModel = optionsMarket.pricingModel();
        estimatedPremium = pricingModel.calculatePremium(
            false,
            spotPrice,
            recommendedStrike,
            DEFAULT_PROTECTION_DURATION,
            iv,
            protectedAmount,
            veREYBal
        );
    }

    /// @notice 检查用户是否有活跃的保护性看跌
    /// @param user            用户地址
    /// @param collateralAsset 抵押资产
    /// @return protected      是否有活跃保护
    /// @return protectionId   保护头寸 ID (0 = 无)
    function isProtected(
        address user,
        address collateralAsset
    ) external view returns (bool protected, uint256 protectionId) {
        if (!hasActiveProtection[user][collateralAsset]) return (false, 0);

        uint256[] memory ids = userProtections[user];
        for (uint256 i = ids.length; i > 0; i--) {
            ProtectionPosition memory pos = protections[ids[i - 1]];
            if (pos.isActive && pos.collateralAsset == collateralAsset && block.timestamp < pos.expiry) {
                return (true, ids[i - 1]);
            }
        }
        return (false, 0);
    }

    /// @notice 获取健康因子 bonus (供 ReyLend 查询)
    /// @param user            用户地址
    /// @param collateralAsset 抵押资产
    /// @return bonus          健康因子 bonus (基点, 0 = 无保护)
    function getHealthFactorBonus(
        address user,
        address collateralAsset
    ) external view returns (uint256 bonus) {
        if (!hasActiveProtection[user][collateralAsset]) return 0;

        uint256[] memory ids = userProtections[user];
        for (uint256 i = ids.length; i > 0; i--) {
            ProtectionPosition memory pos = protections[ids[i - 1]];
            if (pos.isActive && pos.collateralAsset == collateralAsset && block.timestamp < pos.expiry) {
                return HEALTH_FACTOR_BONUS; // 5% bonus
            }
        }
        return 0;
    }

    /// @notice 获取用户所有保护头寸 ID
    function getUserProtections(address user) external view returns (uint256[] memory) {
        return userProtections[user];
    }

    /// @notice 获取保护头寸详情
    function getProtection(uint256 protectionId) external view returns (ProtectionPosition memory) {
        return protections[protectionId];
    }

    /// @notice 清理过期保护 (任何人可调用)
    function cleanExpiredProtections(address user) external {
        uint256[] storage ids = userProtections[user];
        for (uint256 i = 0; i < ids.length; i++) {
            ProtectionPosition storage pos = protections[ids[i]];
            if (pos.isActive && block.timestamp >= pos.expiry) {
                pos.isActive = false;
                emit ProtectionExpired(ids[i]);
            }
        }
        // 更新 hasActiveProtection 标志
        _updateProtectionFlag(user);
    }

    // ============ 内部函数 ============

    /// @dev 估算清算价格
    ///   清算价格 = 用户债务 / (抵押量 × 清算阈值)
    ///   简化计算: 当标的价格下跌到该价位时, 健康因子 = 1
    function _estimateLiquidationPrice(
        address user,
        address collateralAsset,
        address debtAsset
    ) internal view returns (uint256) {
        uint256 userDebt = lendingPool.getUserDebt(user, debtAsset);
        uint256 userDeposit = lendingPool.getUserDeposit(user, collateralAsset);

        if (userDeposit == 0) return 0;

        // 获取债务的 USD 价值
        uint256 debtPrice = priceOracle.getPrice(debtAsset);
        uint256 debtValueUSD = (userDebt * debtPrice) / PRECISION;

        // 清算价格(8精度) = 债务USD价值 / (抵押量 × 清算阈值(这里假设 80%))
        // 简化: 清算价格 ≈ 债务USD / (抵押量 × 0.8)
        uint256 liquidationPrice = (debtValueUSD * PRECISION * 10) / (userDeposit * 8);

        return liquidationPrice;
    }

    /// @dev 更新用户保护标志
    function _updateProtectionFlag(address user) internal {
        uint256[] memory ids = userProtections[user];
        bool hasActive = false;
        for (uint256 i = 0; i < ids.length; i++) {
            ProtectionPosition memory pos = protections[ids[i]];
            if (pos.isActive && block.timestamp < pos.expiry) {
                hasActive = true;
                hasActiveProtection[user][pos.collateralAsset] = true;
            }
        }
        if (!hasActive) {
            // 清除所有抵押资产的标志 (简化处理)
            for (uint256 i = 0; i < ids.length; i++) {
                hasActiveProtection[user][protections[ids[i]].collateralAsset] = false;
            }
        }
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
