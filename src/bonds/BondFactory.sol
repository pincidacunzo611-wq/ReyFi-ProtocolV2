// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {BondNFT} from "./BondNFT.sol";
import {BondPricer} from "./BondPricer.sol";
import {IVeREY} from "../interfaces/IVeREY.sol";
import {IReyBonds} from "../interfaces/IReyBonds.sol";

/// @title BondFactory - 债券工厂
/// @notice 管理债券系列创建、购买、赎回的核心合约
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 债券类型:
///   Stable   — 稳定债券 (1-3月, 3-5% APY, 底层: 协议金库稳定资产)
///   Growth   — 增长债券 (3-12月, 5-12% APY, 底层: 金库策略收益流)
///   Protocol — 协议债券 (6-24月, 以折扣价购买 REY, 收入注入 POL)
///   LP       — LP 债券 (1-6月, 8-15% APY, LP 手续费打包)
///
/// veREY 特权:
///   - 热门债券发行时，veREY 持有者享有 24 小时优先认购窗口
///   - 高 veREY 持有者可获得更高利率的 VIP 债券系列
///
/// 资金流向 (协议债券):
///   用户支付 stablecoin → BondFactory → ProtocolOwnedLiquidity:
///     50% → 添加 REY/USDC LP (协议自有流动性)
///     30% → 金库策略投资
///     20% → 安全基金
contract BondFactory is IReyBonds, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    /// @notice 基点精度
    uint256 public constant BASIS_POINTS = 10000;

    /// @notice veREY 优先认购窗口 (24 小时)
    uint256 public constant PRIORITY_WINDOW = 24 hours;

    /// @notice veREY 最小持有量才可优先认购
    uint256 public constant MIN_VEREY_FOR_PRIORITY = 1_000e18;

    // ============ 状态变量 ============

    /// @notice 债券 NFT 合约
    BondNFT public bondNFT;

    /// @notice 债券定价器 (可替换)
    BondPricer public bondPricer;

    /// @notice veREY 合约 (查询优先认购权)
    IVeREY public veREY;

    /// @notice 协议自有流动性管理合约
    address public polManager;

    /// @notice 协议金库
    address public treasury;

    /// @notice 安全基金
    address public safetyFund;

    /// @notice 债券系列计数器
    uint256 private _nextSeriesId;

    /// @notice 系列 ID → 系列数据
    mapping(uint256 => BondSeries) private _series;

    /// @notice 系列 ID → 系列创建时间 (用于优先认购窗口)
    mapping(uint256 => uint256) public seriesCreatedAt;

    /// @notice 债券 tokenId → 债券数据 (链上快照, BondNFT 也存一份)
    mapping(uint256 => BondData) private _bonds;

    // --- 协议债券专用 ---

    /// @notice 协议债券收入分配: POL 比例 (默认 5000 = 50%)
    uint256 public polShare;

    /// @notice 协议债券收入分配: 金库策略比例 (默认 3000 = 30%)
    uint256 public treasuryInvestShare;

    /// @notice 协议债券收入分配: 安全基金比例 (默认 2000 = 20%)
    uint256 public safetyShare;

    // ============ 事件 ============

    event SeriesCreated(
        uint256 indexed seriesId,
        address indexed underlying,
        BondTier tier,
        uint256 couponRate,
        uint256 maturityDays,
        uint256 maxSupply
    );
    event BondPurchased(
        uint256 indexed bondId,
        uint256 indexed seriesId,
        address indexed buyer,
        uint256 principal,
        uint256 maturityDate
    );
    event BondRedeemed(
        uint256 indexed bondId,
        address indexed holder,
        uint256 payout
    );
    event SeriesDeactivated(uint256 indexed seriesId);
    event BondPricerUpdated(address indexed oldPricer, address indexed newPricer);
    event POLShareUpdated(uint256 polShare, uint256 treasuryShare, uint256 safetyShare);

    // ============ 升级预留存储空间 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化合约
    /// @param _bondNFT     债券 NFT 合约地址
    /// @param _bondPricer  债券定价器地址
    /// @param _veREY       veREY 合约地址
    /// @param _polManager  POL 管理合约地址
    /// @param _treasury    协议金库地址
    /// @param _safetyFund  安全基金地址
    /// @param _owner       合约所有者 (后续转至 TimeLock)
    function initialize(
        address _bondNFT,
        address _bondPricer,
        address _veREY,
        address _polManager,
        address _treasury,
        address _safetyFund,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(_bondNFT != address(0), "BondFactory: invalid BondNFT");
        require(_bondPricer != address(0), "BondFactory: invalid BondPricer");
        require(_veREY != address(0), "BondFactory: invalid veREY");
        require(_polManager != address(0), "BondFactory: invalid POL manager");
        require(_treasury != address(0), "BondFactory: invalid treasury");
        require(_safetyFund != address(0), "BondFactory: invalid safety fund");

        bondNFT = BondNFT(_bondNFT);
        bondPricer = BondPricer(_bondPricer);
        veREY = IVeREY(_veREY);
        polManager = _polManager;
        treasury = _treasury;
        safetyFund = _safetyFund;

        // 默认协议债券收入分配
        polShare = 5000;            // 50% → POL
        treasuryInvestShare = 3000; // 30% → 金库策略
        safetyShare = 2000;         // 20% → 安全基金
    }

    // ============ 系列管理 (仅 DAO 治理) ============

    /// @inheritdoc IReyBonds
    /// @dev 创建新的债券系列，由 DAO 治理决定
    ///      maturityDays 范围: Stable 30-90, Growth 90-365, Protocol 180-730, LP 30-180
    function createSeries(
        address underlying,
        BondTier tier,
        uint256 couponRate,
        uint256 maturityDays,
        uint256 maxSupply
    ) external override onlyOwner returns (uint256 seriesId) {
        require(underlying != address(0), "BondFactory: invalid underlying");
        require(couponRate > 0 && couponRate <= 2000, "BondFactory: rate 0-20%");
        require(maturityDays > 0 && maturityDays <= 730, "BondFactory: maturity 1-730 days");
        require(maxSupply > 0, "BondFactory: maxSupply must > 0");

        seriesId = _nextSeriesId++;

        _series[seriesId] = BondSeries({
            underlying: underlying,
            tier: tier,
            couponRate: couponRate,
            maturityDays: maturityDays,
            maxSupply: maxSupply,
            totalIssued: 0,
            isActive: true
        });

        seriesCreatedAt[seriesId] = block.timestamp;

        emit SeriesCreated(seriesId, underlying, tier, couponRate, maturityDays, maxSupply);
    }

    /// @notice 停用债券系列 (停止发行新债券)
    function deactivateSeries(uint256 seriesId) external onlyOwner {
        require(_series[seriesId].isActive, "BondFactory: series not active");
        _series[seriesId].isActive = false;
        emit SeriesDeactivated(seriesId);
    }

    // ============ 购买债券 ============

    /// @inheritdoc IReyBonds
    /// @dev 购买流程:
    ///      1. 检查系列有效性 & 余量
    ///      2. 检查优先认购窗口 (前 24h veREY 持有者优先)
    ///      3. 转入底层资产
    ///      4. 铸造债券 NFT
    ///      5. 若为协议债券, 按比例分配资金到 POL/金库/安全基金
    function purchaseBond(
        uint256 seriesId,
        uint256 amount
    ) external override nonReentrant returns (uint256 bondId) {
        BondSeries storage series = _series[seriesId];
        require(series.isActive, "BondFactory: series not active");
        require(amount > 0, "BondFactory: amount must > 0");
        require(
            series.totalIssued + amount <= series.maxSupply,
            "BondFactory: exceeds max supply"
        );

        // 优先认购窗口检查: 前 24h 仅 veREY 持有者可购买
        if (block.timestamp < seriesCreatedAt[seriesId] + PRIORITY_WINDOW) {
            require(
                veREY.balanceOf(msg.sender) >= MIN_VEREY_FOR_PRIORITY,
                "BondFactory: priority window, need >= 1000 veREY"
            );
        }

        // 更新系列发行量
        series.totalIssued += amount;

        // 转入底层资产
        IERC20(series.underlying).safeTransferFrom(msg.sender, address(this), amount);

        // 计算到期日
        uint256 maturityDate = block.timestamp + (series.maturityDays * 1 days);

        // 铸造债券 NFT
        bondId = bondNFT.mint(
            msg.sender,
            seriesId,
            amount,
            series.couponRate,
            maturityDate,
            BondNFT.BondTier(uint8(series.tier)),
            series.underlying
        );

        // 存储债券数据快照
        _bonds[bondId] = BondData({
            seriesId: seriesId,
            principal: amount,
            couponRate: series.couponRate,
            purchaseDate: block.timestamp,
            maturityDate: maturityDate,
            tier: series.tier,
            isRedeemed: false
        });

        // 根据债券类型分配资金
        _distributeFunds(series.tier, series.underlying, amount);

        emit BondPurchased(bondId, seriesId, msg.sender, amount, maturityDate);
    }

    // ============ 赎回债券 ============

    /// @inheritdoc IReyBonds
    /// @dev 赎回流程:
    ///      1. 验证到期 & 未赎回
    ///      2. 计算到期收益 (本金 + 利息)
    ///      3. 标记已赎回
    ///      4. 转出资金给持有者
    function redeemBond(uint256 bondId) external override nonReentrant returns (uint256 payout) {
        require(bondNFT.ownerOf(bondId) == msg.sender, "BondFactory: not bond owner");

        BondData storage bond = _bonds[bondId];
        require(!bond.isRedeemed, "BondFactory: already redeemed");
        require(block.timestamp >= bond.maturityDate, "BondFactory: not matured yet");

        // 计算到期收益
        BondSeries memory series = _series[bond.seriesId];
        payout = bondPricer.calculatePayout(
            bond.principal,
            bond.couponRate,
            series.maturityDays
        );

        // 标记已赎回
        bond.isRedeemed = true;
        bondNFT.markRedeemed(bondId, payout);

        // 支付 (本金 + 利息)
        IERC20(series.underlying).safeTransfer(msg.sender, payout);

        emit BondRedeemed(bondId, msg.sender, payout);
    }

    // ============ 资金分配 ============

    event StableBondFundsReserved(address indexed token, uint256 amount);
    event GrowthBondFundsInvested(address indexed token, uint256 amount, address indexed treasury);
    event LPBondFundsDeployed(address indexed token, uint256 amount, address indexed polManager);
    event ProtocolBondFundsDistributed(
        address indexed token,
        uint256 polAmount,
        uint256 treasuryAmount,
        uint256 safetyAmount
    );

    /// @dev 根据债券类型路由资金到对应的分配策略
    /// @param tier       债券类型
    /// @param token      底层资产地址
    /// @param amount     资金总量
    function _distributeFunds(BondTier tier, address token, uint256 amount) internal {
        if (tier == BondTier.Stable) {
            _distributeStableBondFunds(token, amount);
        } else if (tier == BondTier.Growth) {
            _distributeGrowthBondFunds(token, amount);
        } else if (tier == BondTier.Protocol) {
            _distributeProtocolBondFunds(token, amount);
        } else if (tier == BondTier.LP) {
            _distributeLPBondFunds(token, amount);
        }
    }

    /// @dev 稳定债券: 资金留在 BondFactory 合约内作为赎回储备
    ///      不做外部转移 — 到期时直接从合约余额支付本金 + 利息
    ///      适用于低风险、短期(1-3月)、低收益(3-5% APY)
    ///      利息来源: 协议其他收入补贴 (由 DAO 治理确保偿付能力)
    function _distributeStableBondFunds(address token, uint256 amount) internal {
        // 资金已在 purchaseBond 中 safeTransferFrom 到本合约
        // 无需再转移, 留在合约内作为即时赎回储备
        emit StableBondFundsReserved(token, amount);
    }

    /// @dev 增长债券: 资金全额转入金库进行主动策略投资
    ///      金库通过 DeFi 策略(借贷/流动性挖矿/结构化产品)产生收益
    ///      到期收益来自策略回报，适用于中长期(3-12月)、中等收益(5-12% APY)
    ///      ⚠️ 赎回时需确保金库有足够流动性偿付
    function _distributeGrowthBondFunds(address token, uint256 amount) internal {
        IERC20(token).safeTransfer(treasury, amount);
        emit GrowthBondFundsInvested(token, amount, treasury);
    }

    /// @dev 协议债券: 资金按比例分配到 POL/金库/安全基金
    ///      50% → POL (添加 REY/stablecoin LP, 协议拥有的流动性)
    ///      30% → 金库策略投资
    ///      20% → 安全基金
    function _distributeProtocolBondFunds(address token, uint256 amount) internal {
        uint256 polAmount = (amount * polShare) / BASIS_POINTS;
        uint256 treasuryAmount = (amount * treasuryInvestShare) / BASIS_POINTS;
        uint256 safetyAmount = amount - polAmount - treasuryAmount;

        if (polAmount > 0) {
            IERC20(token).safeTransfer(polManager, polAmount);
        }
        if (treasuryAmount > 0) {
            IERC20(token).safeTransfer(treasury, treasuryAmount);
        }
        if (safetyAmount > 0) {
            IERC20(token).safeTransfer(safetyFund, safetyAmount);
        }

        emit ProtocolBondFundsDistributed(token, polAmount, treasuryAmount, safetyAmount);
    }

    /// @dev LP 债券: 资金转入 POL 管理合约用于组建 LP
    ///      POL Manager 负责:
    ///        1. 将资金与 REY 配对添加 LP
    ///        2. 质押 LP 到 LiquidityMining 赚取挖矿奖励
    ///        3. 收集手续费并复投
    ///      到期时从 LP 手续费收入支付利息 (8-15% APY)
    function _distributeLPBondFunds(address token, uint256 amount) internal {
        IERC20(token).safeTransfer(polManager, amount);
        emit LPBondFundsDeployed(token, amount, polManager);
    }

    // ============ 查询操作 ============

    /// @inheritdoc IReyBonds
    function getSeries(uint256 seriesId) external view override returns (BondSeries memory) {
        return _series[seriesId];
    }

    /// @inheritdoc IReyBonds
    function getBondData(uint256 bondId) external view override returns (BondData memory) {
        return _bonds[bondId];
    }

    /// @inheritdoc IReyBonds
    function calculatePayout(uint256 bondId) external view override returns (uint256) {
        BondData memory bond = _bonds[bondId];
        BondSeries memory series = _series[bond.seriesId];
        return bondPricer.calculatePayout(
            bond.principal,
            bond.couponRate,
            series.maturityDays
        );
    }

    /// @inheritdoc IReyBonds
    function isMatured(uint256 bondId) external view override returns (bool) {
        return block.timestamp >= _bonds[bondId].maturityDate;
    }

    /// @notice 获取系列数量
    function seriesCount() external view returns (uint256) {
        return _nextSeriesId;
    }

    /// @notice 获取系列剩余可发行量
    function remainingSupply(uint256 seriesId) external view returns (uint256) {
        BondSeries memory series = _series[seriesId];
        return series.maxSupply - series.totalIssued;
    }

    // ============ 管理操作 (DAO 治理) ============

    /// @notice 更新债券定价器 (可替换合约)
    function setBondPricer(address _newPricer) external onlyOwner {
        require(_newPricer != address(0), "BondFactory: invalid pricer");
        address oldPricer = address(bondPricer);
        bondPricer = BondPricer(_newPricer);
        emit BondPricerUpdated(oldPricer, _newPricer);
    }

    /// @notice 更新协议债券收入分配比例
    function setPOLDistribution(
        uint256 _polShare,
        uint256 _treasuryInvestShare,
        uint256 _safetyShare
    ) external onlyOwner {
        require(
            _polShare + _treasuryInvestShare + _safetyShare == BASIS_POINTS,
            "BondFactory: shares must sum to 10000"
        );
        polShare = _polShare;
        treasuryInvestShare = _treasuryInvestShare;
        safetyShare = _safetyShare;
        emit POLShareUpdated(_polShare, _treasuryInvestShare, _safetyShare);
    }

    /// @notice 更新 POL 管理合约地址
    function setPOLManager(address _polManager) external onlyOwner {
        require(_polManager != address(0), "BondFactory: invalid address");
        polManager = _polManager;
    }

    /// @notice 更新金库地址
    function setTreasury(address _treasury) external onlyOwner {
        require(_treasury != address(0), "BondFactory: invalid address");
        treasury = _treasury;
    }

    /// @notice 更新安全基金地址
    function setSafetyFund(address _safetyFund) external onlyOwner {
        require(_safetyFund != address(0), "BondFactory: invalid address");
        safetyFund = _safetyFund;
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
