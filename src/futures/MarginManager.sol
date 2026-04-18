// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IReyLend.sol";
import "../interfaces/IPriceOracle.sol";
import "../interfaces/IVeREY.sol";

/// @title MarginManager - 保证金管理 (支持 rToken 生息保证金)
/// @notice 管理永续合约的保证金存取、价值计算、rToken 生息保证金
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 核心特性 — 生息保证金:
///   传统期货: 保证金 = 闲置 USDC (0% 收益)
///   ReyFi期货: 保证金 = rUSDC (持续生息 3-8% APY!)
///   用户的期货保证金同时在 ReyLend 中生息!
///   → 即使期货交易持平, 用户依然获得借贷利息收入
///
/// 支持的保证金类型:
///   1. 原始资产 (USDC, WETH 等) — 直接存入
///   2. rToken (rUSDC, rETH 等)  — 生息保证金, 存入即生息
///   3. LP Token                  — 特殊保证金, 有额外折扣
///
/// 联动设计:
///   ReyLend → rToken 作为保证金 (生息!)
///   PriceOracle → 保证金价值计算
///   veREY → 清算宽限期
contract MarginManager is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    uint256 public constant PRICE_PRECISION = 1e8;
    uint256 public constant BASIS_POINTS = 10_000;

    /// @notice rToken 保证金折扣率 (95%, 即 rToken 按 95% 面值计算)
    uint256 public constant RTOKEN_DISCOUNT = 9_500;
    /// @notice LP Token 保证金折扣率 (80%, LP 价格波动更大)
    uint256 public constant LP_TOKEN_DISCOUNT = 8_000;

    // ============ 数据结构 ============

    /// @notice 保证金类型
    enum MarginType {
        Raw, // 原始资产 (USDC, WETH)
        RToken, // rToken (rUSDC, rETH) — 生息!
        LPToken // LP Token
    }

    /// @notice 用户保证金账户
    struct MarginAccount {
        address asset; // 保证金资产地址
        MarginType marginType; // 保证金类型
        uint256 balance; // 保证金余额
        uint256 lockedAmount; // 已锁定 (被头寸占用)
        uint256 depositTime; // 最后存入时间
    }

    /// @notice 支持的保证金资产配置
    struct MarginAssetConfig {
        bool isSupported; // 是否支持
        MarginType marginType; // 保证金类型
        uint256 discountRate; // 折扣率 (基点, 10000 = 100%)
        address underlyingAsset; // 底层资产 (rToken → 底层, 其他 → 自身)
    }

    // ============ 状态变量 ============

    /// @notice ReyLend 引用 (rToken 价值查询)
    IReyLend public lendingPool;
    /// @notice PriceOracle 引用
    IPriceOracle public priceOracle;
    /// @notice veREY 引用
    IVeREY public veREY;

    /// @notice PerpetualMarket 合约地址 (唯一有权锁定/解锁保证金)
    address public perpetualMarket;

    /// @notice 保证金资产配置: 资产地址 → MarginAssetConfig
    mapping(address => MarginAssetConfig) public marginAssets;

    /// @notice 用户保证金账户: 用户 → 保证金资产 → MarginAccount
    mapping(address => mapping(address => MarginAccount)) public marginAccounts;

    /// @notice 用户的保证金资产列表: 用户 → 资产地址列表
    mapping(address => address[]) public userMarginAssets;

    /// @notice 保险基金余额 (计价资产)
    mapping(address => uint256) public insuranceFund;

    // ============ 事件 ============

    event MarginDeposited(
        address indexed user,
        address indexed asset,
        uint256 amount,
        MarginType marginType
    );
    event MarginWithdrawn(
        address indexed user,
        address indexed asset,
        uint256 amount
    );
    event MarginLocked(
        address indexed user,
        address indexed asset,
        uint256 amount
    );
    event MarginUnlocked(
        address indexed user,
        address indexed asset,
        uint256 amount
    );
    event MarginAssetConfigured(
        address indexed asset,
        MarginType marginType,
        uint256 discountRate
    );
    event InsuranceFundDeposited(address indexed asset, uint256 amount);
    event InsuranceFundWithdrawn(address indexed asset, uint256 amount);

    // ============ 修饰符 ============

    modifier onlyPerpetualMarket() {
        require(
            msg.sender == perpetualMarket,
            "MarginManager: only PerpetualMarket"
        );
        _;
    }

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化保证金管理器
    /// @param _lendingPool     ReyLend 地址
    /// @param _priceOracle     PriceOracle 地址
    /// @param _veREY           veREY 地址
    /// @param _perpetualMarket PerpetualMarket 地址
    /// @param _owner           合约所有者
    function initialize(
        address _lendingPool,
        address _priceOracle,
        address _veREY,
        address _perpetualMarket,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(
            _lendingPool != address(0) &&
                _priceOracle != address(0) &&
                _veREY != address(0) &&
                _perpetualMarket != address(0),
            "MarginManager: zero address"
        );

        lendingPool = IReyLend(_lendingPool);
        priceOracle = IPriceOracle(_priceOracle);
        veREY = IVeREY(_veREY);
        perpetualMarket = _perpetualMarket;
    }

    // ============ 保证金资产配置 ============

    /// @notice 配置支持的保证金资产
    /// @param asset           资产地址
    /// @param marginType      保证金类型
    /// @param discountRate    折扣率 (基点)
    /// @param underlyingAsset 底层资产 (rToken 的底层, 非 rToken 填自身)
    function configureMarginAsset(
        address asset,
        MarginType marginType,
        uint256 discountRate,
        address underlyingAsset
    ) external onlyOwner {
        require(asset != address(0), "MarginManager: zero address");
        require(
            discountRate > 0 && discountRate <= BASIS_POINTS,
            "MarginManager: invalid discount"
        );

        marginAssets[asset] = MarginAssetConfig({
            isSupported: true,
            marginType: marginType,
            discountRate: discountRate,
            underlyingAsset: underlyingAsset
        });

        emit MarginAssetConfigured(asset, marginType, discountRate);
    }

    // ============ 保证金操作 ============

    /// @notice 存入保证金
    /// @param asset  保证金资产地址
    /// @param amount 存入数量
    function deposit(address asset, uint256 amount) external nonReentrant {
        require(amount > 0, "MarginManager: zero amount");
        MarginAssetConfig memory config = marginAssets[asset];
        require(config.isSupported, "MarginManager: unsupported asset");

        // 转入资产
        IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);

        // 更新账户
        MarginAccount storage account = marginAccounts[msg.sender][asset];
        if (account.balance == 0 && account.asset == address(0)) {
            // 新账户
            account.asset = asset;
            account.marginType = config.marginType;
            userMarginAssets[msg.sender].push(asset);
        }
        account.balance += amount;
        account.depositTime = block.timestamp;

        emit MarginDeposited(msg.sender, asset, amount, config.marginType);
    }

    /// @notice 提取保证金 (仅可提取未被锁定的部分)
    /// @param asset  保证金资产地址
    /// @param amount 提取数量
    function withdraw(address asset, uint256 amount) external nonReentrant {
        require(amount > 0, "MarginManager: zero amount");

        MarginAccount storage account = marginAccounts[msg.sender][asset];
        uint256 available = account.balance - account.lockedAmount;
        require(
            amount <= available,
            "MarginManager: insufficient available margin"
        );

        account.balance -= amount;
        IERC20(asset).safeTransfer(msg.sender, amount);

        emit MarginWithdrawn(msg.sender, asset, amount);
    }

    /// @notice 锁定保证金 (仅 PerpetualMarket 可调用)
    /// @dev 当用户开仓时, PerpetualMarket 调用此函数锁定保证金
    /// @param user   用户地址
    /// @param asset  保证金资产
    /// @param amount 锁定数量
    function lock(
        address user,
        address asset,
        uint256 amount
    ) external onlyPerpetualMarket {
        MarginAccount storage account = marginAccounts[user][asset];
        uint256 available = account.balance - account.lockedAmount;
        require(
            amount <= available,
            "MarginManager: insufficient margin to lock"
        );

        account.lockedAmount += amount;
        emit MarginLocked(user, asset, amount);
    }

    /// @notice 解锁保证金 (仅 PerpetualMarket 可调用)
    /// @dev 当用户平仓时, PerpetualMarket 调用此函数解锁保证金
    /// @param user   用户地址
    /// @param asset  保证金资产
    /// @param amount 解锁数量
    function unlock(
        address user,
        address asset,
        uint256 amount
    ) external onlyPerpetualMarket {
        MarginAccount storage account = marginAccounts[user][asset];
        require(
            amount <= account.lockedAmount,
            "MarginManager: unlock exceeds locked"
        );

        account.lockedAmount -= amount;
        emit MarginUnlocked(user, asset, amount);
    }

    /// @notice 从用户保证金中扣除 (清算时使用)
    /// @param user   用户地址
    /// @param asset  保证金资产
    /// @param amount 扣除数量
    /// @return actual 实际扣除数量
    function deduct(
        address user,
        address asset,
        uint256 amount
    ) external onlyPerpetualMarket returns (uint256 actual) {
        MarginAccount storage account = marginAccounts[user][asset];
        actual = amount > account.balance ? account.balance : amount;

        account.balance -= actual;
        if (account.lockedAmount > account.balance) {
            account.lockedAmount = account.balance;
        }
    }

    /// @notice 向用户保证金中增加 (盈利结算)
    /// @param user   用户地址
    /// @param asset  保证金资产
    /// @param amount 增加数量
    function credit(
        address user,
        address asset,
        uint256 amount
    ) external onlyPerpetualMarket {
        marginAccounts[user][asset].balance += amount;
    }

    // ============ 保险基金 ============

    /// @notice 存入保险基金 (清算罚金)
    function depositToInsuranceFund(
        address asset,
        uint256 amount
    ) external onlyPerpetualMarket {
        insuranceFund[asset] += amount;
        emit InsuranceFundDeposited(asset, amount);
    }

    /// @notice 从保险基金提取 (弥补坏账)
    function withdrawFromInsuranceFund(
        address asset,
        uint256 amount
    ) external onlyPerpetualMarket returns (uint256 actual) {
        actual = amount > insuranceFund[asset] ? insuranceFund[asset] : amount;
        insuranceFund[asset] -= actual;
        emit InsuranceFundWithdrawn(asset, actual);
    }

    // ============ 查询操作 ============

    /// @notice 获取用户保证金价值 (USD, 含折扣)
    /// @param user  用户地址
    /// @param asset 保证金资产
    /// @return valueUSD 折扣后 USD 价值 (8位精度)
    function getMarginValueUSD(
        address user,
        address asset
    ) external view returns (uint256 valueUSD) {
        MarginAccount memory account = marginAccounts[user][asset];
        if (account.balance == 0) return 0;

        MarginAssetConfig memory config = marginAssets[asset];

        // 获取资产价格
        address priceAsset = config.underlyingAsset != address(0)
            ? config.underlyingAsset
            : asset;
        uint256 price = priceOracle.getPrice(priceAsset);

        // 计算原始 USD 价值
        valueUSD = (account.balance * price) / PRECISION;

        // 应用折扣
        valueUSD = (valueUSD * config.discountRate) / BASIS_POINTS;
    }

    /// @notice 获取用户在所有保证金资产上的总 USD 价值
    /// @param user 用户地址
    /// @return totalValueUSD 总 USD 价值 (8位精度)
    function getTotalMarginValueUSD(
        address user
    ) external view returns (uint256 totalValueUSD) {
        address[] memory assets = userMarginAssets[user];
        for (uint256 i = 0; i < assets.length; i++) {
            MarginAccount memory account = marginAccounts[user][assets[i]];
            if (account.balance == 0) continue;

            MarginAssetConfig memory config = marginAssets[assets[i]];
            address priceAsset = config.underlyingAsset != address(0)
                ? config.underlyingAsset
                : assets[i];
            uint256 price = priceOracle.getPrice(priceAsset);

            uint256 value = (account.balance * price) / PRECISION;
            value = (value * config.discountRate) / BASIS_POINTS;
            totalValueUSD += value;
        }
    }

    /// @notice 获取用户可用保证金 (未锁定部分)
    /// @param user  用户地址
    /// @param asset 保证金资产
    /// @return available 可用保证金
    function getAvailableMargin(
        address user,
        address asset
    ) external view returns (uint256 available) {
        MarginAccount memory account = marginAccounts[user][asset];
        available = account.balance > account.lockedAmount
            ? account.balance - account.lockedAmount
            : 0;
    }

    /// @notice 获取用户保证金账户详情
    function getMarginAccount(
        address user,
        address asset
    ) external view returns (MarginAccount memory) {
        return marginAccounts[user][asset];
    }

    /// @notice 获取用户所有保证金资产列表
    function getUserMarginAssets(
        address user
    ) external view returns (address[] memory) {
        return userMarginAssets[user];
    }

    /// @notice 检查保证金是否为 rToken (生息类型)
    function isYieldBearingMargin(address asset) external view returns (bool) {
        return marginAssets[asset].marginType == MarginType.RToken;
    }

    /// @notice 获取保险基金余额
    function getInsuranceFundBalance(
        address asset
    ) external view returns (uint256) {
        return insuranceFund[asset];
    }

    // ============ 管理 ============

    /// @notice 更新 PerpetualMarket 地址
    function setPerpetualMarket(address _perpetualMarket) external onlyOwner {
        require(_perpetualMarket != address(0), "MarginManager: zero address");
        perpetualMarket = _perpetualMarket;
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
