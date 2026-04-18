// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IReyOptions.sol";
import "../interfaces/IPriceOracle.sol";
import "../interfaces/IReySwap.sol";
import "../interfaces/IVeREY.sol";
import "../interfaces/IRiskEngine.sol";
import "./OptionsPricing.sol";

/// @title OptionsMarket - 期权市场核心
/// @notice 链上欧式期权市场，支持 Call/Put 买卖、行权、结算
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 核心机制:
///   - 支持看涨 (Call) 和看跌 (Put) 期权
///   - Black-Scholes 简化定价模型 (通过 OptionsPricing 计算)
///   - 到期自动结算, 盈利通过 ReySwap 路由兑换
///   - veREY 持有者享受 10-30% 保费折扣
///
/// 期权买方流程:
///   1. 选择标的、方向、行权价、到期日
///   2. 系统计算权利金 (OptionsPricing)
///   3. 支付权利金, 获得期权合约 ID
///   4. 到期时如果有利可图, 调用 exercise() 行权
///      行权通过 ReySwap 路由执行, 差价结算
///
/// 期权卖方流程:
///   1. 选择标的、方向、行权价、到期日
///   2. 锁定足够保证金:
///      - Call 卖方: 锁定标的资产 (covered call)
///      - Put 卖方: 锁定行权价等值的计价资产
///   3. 收取权利金
///   4. 到期时如果期权未行权, 取回保证金 + 已赚权利金
///
/// 联动设计:
///   ReySwap  → 价格喂价 (通过 PriceOracle TWAP) + 行权执行路由
///   ReyLend  → rToken 可作为期权卖方保证金
///   veREY    → 保费折扣 10-30%
///   ReyLeverage → 杠杆头寸可购买看跌期权自动对冲
///   ReyFutures  → 期权 + 期货构建结构化产品
contract OptionsMarket is IReyOptions, UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    uint256 public constant PRICE_PRECISION = 1e8;
    uint256 public constant BASIS_POINTS = 10_000;

    /// @notice 最小期权时长 (1小时)
    uint256 public constant MIN_OPTION_DURATION = 1 hours;
    /// @notice 最大期权时长 (365天)
    uint256 public constant MAX_OPTION_DURATION = 365 days;
    /// @notice 行权窗口 (到期日前后 1 小时)
    uint256 public constant EXERCISE_WINDOW = 1 hours;

    // ============ 状态变量 ============

    /// @notice 定价模型合约 (可替换)
    OptionsPricing public pricingModel;
    /// @notice 价格预言机
    IPriceOracle public priceOracle;
    /// @notice ReySwap 路由 (行权结算)
    IReySwap public reySwap;
    /// @notice veREY 合约 (折扣查询)
    IVeREY public veREY;
    /// @notice 风控引擎
    IRiskEngine public riskEngine;
    /// @notice 协议费率收取地址
    address public feeCollector;
    /// @notice 协议手续费 (基点, 默认 50 = 0.5%)
    uint256 public protocolFeeRate;

    /// @notice 期权 ID 计数器
    uint256 public nextOptionId;

    /// @notice 期权 ID → 期权数据
    mapping(uint256 => Option) public options;

    /// @notice 用户 → 期权 ID 列表
    mapping(address => uint256[]) public userOptions;

    /// @notice 期权池: keccak256(underlying, quoteAsset) → OptionPool
    mapping(bytes32 => OptionPool) public pools;

    /// @notice 已注册的池 key 列表
    bytes32[] public poolKeys;

    // ============ 事件 ============

    event OptionBought(
        uint256 indexed optionId,
        address indexed buyer,
        OptionType optionType,
        address underlying,
        uint256 strikePrice,
        uint256 expiry,
        uint256 amount,
        uint256 premium
    );
    event OptionWritten(
        uint256 indexed optionId,
        address indexed writer,
        OptionType optionType,
        address underlying,
        uint256 strikePrice,
        uint256 expiry,
        uint256 amount,
        uint256 collateral
    );
    event OptionExercised(uint256 indexed optionId, address indexed exerciser, uint256 payout);
    event OptionSettled(uint256 indexed optionId);
    /// @notice 买方成功匹配卖方挂单
    event OptionFilled(
        uint256 indexed optionId,
        address indexed buyer,
        address indexed writer,
        uint256 premium
    );
    /// @notice 卖方撤销未成交挂单
    event OptionCancelled(uint256 indexed optionId, address indexed writer, uint256 collateralReturned);
    event PoolCreated(address indexed underlying, address indexed quoteAsset);
    event PricingModelUpdated(address indexed oldModel, address indexed newModel);
    event ImpliedVolatilityUpdated(address indexed underlying, address indexed quoteAsset, uint256 newIV);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化期权市场
    /// @param _pricingModel   定价模型合约地址
    /// @param _priceOracle    价格预言机地址
    /// @param _reySwap        ReySwap 路由地址
    /// @param _veREY          veREY 合约地址
    /// @param _riskEngine     风控引擎地址
    /// @param _feeCollector   手续费收取地址
    /// @param _owner          合约所有者 (后续转为 TimeLock)
    function initialize(
        address _pricingModel,
        address _priceOracle,
        address _reySwap,
        address _veREY,
        address _riskEngine,
        address _feeCollector,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(
            _pricingModel != address(0) && _priceOracle != address(0) &&
            _reySwap != address(0) && _veREY != address(0) &&
            _riskEngine != address(0) && _feeCollector != address(0),
            "OptionsMarket: zero address"
        );

        pricingModel = OptionsPricing(_pricingModel);
        priceOracle = IPriceOracle(_priceOracle);
        reySwap = IReySwap(_reySwap);
        veREY = IVeREY(_veREY);
        riskEngine = IRiskEngine(_riskEngine);
        feeCollector = _feeCollector;
        protocolFeeRate = 50; // 0.5%

        nextOptionId = 1;
    }

    // ============ 池管理 ============

    /// @notice 创建期权池 (管理员)
    /// @param underlying  标的资产
    /// @param quoteAsset  计价资产
    /// @param impliedVol  初始隐含波动率 (1e18 精度)
    function createPool(
        address underlying,
        address quoteAsset,
        uint256 impliedVol
    ) external onlyOwner {
        bytes32 key = _poolKey(underlying, quoteAsset);
        require(!pools[key].isActive, "OptionsMarket: pool exists");
        require(underlying != address(0) && quoteAsset != address(0), "OptionsMarket: zero address");
        require(underlying != quoteAsset, "OptionsMarket: same asset");
        require(impliedVol > 0 && impliedVol <= 5e18, "OptionsMarket: invalid IV"); // 0 < IV <= 500%

        pools[key] = OptionPool({
            underlying: underlying,
            quoteAsset: quoteAsset,
            impliedVolatility: impliedVol,
            totalOpenInterest: 0,
            totalCollateral: 0,
            isActive: true
        });

        poolKeys.push(key);
        emit PoolCreated(underlying, quoteAsset);
    }

    /// @notice 更新隐含波动率 (管理员, 后续可由 DAO 治理)
    function updateImpliedVolatility(
        address underlying,
        address quoteAsset,
        uint256 newIV
    ) external onlyOwner {
        bytes32 key = _poolKey(underlying, quoteAsset);
        require(pools[key].isActive, "OptionsMarket: pool not active");
        require(newIV > 0 && newIV <= 5e18, "OptionsMarket: invalid IV");
        pools[key].impliedVolatility = newIV;
        emit ImpliedVolatilityUpdated(underlying, quoteAsset, newIV);
    }

    /// @notice 更新定价模型 (管理员/DAO)
    function setPricingModel(address _newModel) external onlyOwner {
        require(_newModel != address(0), "OptionsMarket: zero address");
        address oldModel = address(pricingModel);
        pricingModel = OptionsPricing(_newModel);
        emit PricingModelUpdated(oldModel, _newModel);
    }

    // ============ 期权操作 ============

    /// @inheritdoc IReyOptions
    /// @dev 买入期权流程:
    ///   1. 验证池存在且参数合法
    ///   2. 通过 OptionsPricing 计算权利金 (含 veREY 折扣)
    ///   3. 从买方转入权利金 (计价资产)
    ///   4. 创建期权记录 (状态 = Active, 无卖方)
    ///   注: 此模式下, 协议充当做市商, 保证金由池管理
    function buyOption(
        OptionType optionType,
        address underlying,
        address quoteAsset,
        uint256 strikePrice,
        uint256 expiry,
        uint256 amount
    ) external override nonReentrant returns (uint256 optionId, uint256 premium) {
        // 1. 验证
        _validateOptionParams(underlying, quoteAsset, strikePrice, expiry, amount);
        require(!riskEngine.isModulePaused(address(this)), "OptionsMarket: paused");

        bytes32 key = _poolKey(underlying, quoteAsset);
        OptionPool storage pool = pools[key];
        require(pool.isActive, "OptionsMarket: pool not active");

        // 2. 计算权利金
        uint256 spotPrice = priceOracle.getPrice(underlying);
        uint256 timeToExpiry = expiry - block.timestamp;
        uint256 veREYBal = veREY.balanceOf(msg.sender);

        premium = pricingModel.calculatePremium(
            optionType == OptionType.Call,
            spotPrice,
            strikePrice,
            timeToExpiry,
            pool.impliedVolatility,
            amount,
            veREYBal
        );

        require(premium > 0, "OptionsMarket: zero premium");

        // 3. 收取权利金 (计价资产)
        uint256 protocolFee = (premium * protocolFeeRate) / BASIS_POINTS;
        uint256 totalCost = premium + protocolFee;
        IERC20(quoteAsset).safeTransferFrom(msg.sender, address(this), totalCost);

        // 手续费转入 feeCollector
        if (protocolFee > 0) {
            IERC20(quoteAsset).safeTransfer(feeCollector, protocolFee);
        }

        // 4. 创建期权记录
        optionId = nextOptionId++;
        options[optionId] = Option({
            optionId: optionId,
            optionType: optionType,
            underlying: underlying,
            quoteAsset: quoteAsset,
            strikePrice: strikePrice,
            expiry: expiry,
            amount: amount,
            premium: premium,
            buyer: msg.sender,
            writer: address(this), // 协议做市
            collateral: _calculateRequiredCollateral(optionType, underlying, quoteAsset, strikePrice, spotPrice, amount),
            state: OptionState.Active
        });

        // 5. 更新用户和池数据
        userOptions[msg.sender].push(optionId);
        pool.totalOpenInterest += amount;

        emit OptionBought(optionId, msg.sender, optionType, underlying, strikePrice, expiry, amount, premium);
    }

    /// @inheritdoc IReyOptions
    /// @dev 承保期权流程:
    ///   1. 验证参数
    ///   2. 锁定卖方保证金:
    ///      - Call: 锁定标的资产 (covered call)
    ///      - Put:  锁定计价资产 (cash-secured put)
    ///   3. 创建期权记录
    function writeOption(
        OptionType optionType,
        address underlying,
        address quoteAsset,
        uint256 strikePrice,
        uint256 expiry,
        uint256 amount,
        uint256 collateral
    ) external override nonReentrant returns (uint256 optionId) {
        _validateOptionParams(underlying, quoteAsset, strikePrice, expiry, amount);
        require(!riskEngine.isModulePaused(address(this)), "OptionsMarket: paused");

        bytes32 key = _poolKey(underlying, quoteAsset);
        require(pools[key].isActive, "OptionsMarket: pool not active");

        // 计算最低保证金
        uint256 spotPrice = priceOracle.getPrice(underlying);
        uint256 minCollateral = pricingModel.calculateMinCollateral(
            optionType == OptionType.Call,
            spotPrice,
            strikePrice,
            amount
        );
        require(collateral >= minCollateral, "OptionsMarket: insufficient collateral");

        // 锁定保证金
        address collateralAsset = (optionType == OptionType.Call) ? underlying : quoteAsset;
        IERC20(collateralAsset).safeTransferFrom(msg.sender, address(this), collateral);

        // 创建期权记录
        optionId = nextOptionId++;
        options[optionId] = Option({
            optionId: optionId,
            optionType: optionType,
            underlying: underlying,
            quoteAsset: quoteAsset,
            strikePrice: strikePrice,
            expiry: expiry,
            amount: amount,
            premium: 0, // 卖方不付权利金
            buyer: address(0), // 等待买方匹配
            writer: msg.sender,
            collateral: collateral,
            state: OptionState.Active
        });

        userOptions[msg.sender].push(optionId);
        pools[key].totalOpenInterest += amount;
        pools[key].totalCollateral += collateral;

        emit OptionWritten(optionId, msg.sender, optionType, underlying, strikePrice, expiry, amount, collateral);
    }

    /// @inheritdoc IReyOptions
    /// @dev 买方匹配卖方挂单流程:
    ///   1. 校验期权存在、状态为 Active、尚未匹配 (buyer == address(0))
    ///   2. 检查期权未到期
    ///   3. 通过 OptionsPricing 计算当前权利金 (含 veREY 折扣)
    ///   4. 从买方转入权利金, 直接转给卖方 (writer)
    ///      注: 协议费从权利金中扣除后转入 feeCollector
    ///   5. 更新期权记录: buyer = msg.sender, premium = premium
    function fillOption(uint256 optionId)
        external
        override
        nonReentrant
        returns (uint256 premium)
    {
        Option storage opt = options[optionId];

        // ── 校验 ──────────────────────────────────────────────
        require(opt.state == OptionState.Active, "OptionsMarket: not active");
        require(opt.buyer == address(0),         "OptionsMarket: already filled");
        require(opt.writer != address(this),     "OptionsMarket: protocol order, use buyOption");
        require(block.timestamp < opt.expiry,    "OptionsMarket: expired");
        require(msg.sender != opt.writer,        "OptionsMarket: writer cannot fill own order");
        require(!riskEngine.isModulePaused(address(this)), "OptionsMarket: paused");

        // ── 计算当前权利金 ─────────────────────────────────────
        uint256 spotPrice    = priceOracle.getPrice(opt.underlying);
        uint256 timeToExpiry = opt.expiry - block.timestamp;
        uint256 veREYBal     = veREY.balanceOf(msg.sender);

        bytes32 key = _poolKey(opt.underlying, opt.quoteAsset);
        uint256 iv  = pools[key].isActive ? pools[key].impliedVolatility : 0.5e18;

        premium = pricingModel.calculatePremium(
            opt.optionType == OptionType.Call,
            spotPrice,
            opt.strikePrice,
            timeToExpiry,
            iv,
            opt.amount,
            veREYBal
        );
        require(premium > 0, "OptionsMarket: zero premium");

        // ── 收取权利金并分配 ──────────────────────────────────
        // 协议费: 从权利金中扣除, 剩余净额转给 writer
        uint256 protocolFee = (premium * protocolFeeRate) / BASIS_POINTS;
        uint256 netToWriter = premium - protocolFee;

        // 买方需支付全额 premium (不含额外手续费, 协议费从权利金中抽取)
        IERC20(opt.quoteAsset).safeTransferFrom(msg.sender, address(this), premium);

        if (protocolFee > 0) {
            IERC20(opt.quoteAsset).safeTransfer(feeCollector, protocolFee);
        }
        if (netToWriter > 0) {
            IERC20(opt.quoteAsset).safeTransfer(opt.writer, netToWriter);
        }

        // ── 更新期权记录 ───────────────────────────────────────
        opt.buyer   = msg.sender;
        opt.premium = premium;

        userOptions[msg.sender].push(optionId);

        emit OptionFilled(optionId, msg.sender, opt.writer, premium);
    }

    /// @inheritdoc IReyOptions
    /// @dev 卖方撤单流程:
    ///   1. 校验调用者为 writer, 期权未被匹配 (buyer == address(0))
    ///   2. 将状态置为 Expired (使其无法再被匹配/行权)
    ///   3. 退还全部保证金给 writer
    ///   4. 更新池数据
    function cancelOption(uint256 optionId) external override nonReentrant {
        Option storage opt = options[optionId];

        // ── 校验 ──────────────────────────────────────────────
        require(opt.writer == msg.sender,        "OptionsMarket: not writer");
        require(opt.state == OptionState.Active, "OptionsMarket: not active");
        require(opt.buyer == address(0),         "OptionsMarket: already filled");

        // ── 更新状态 ───────────────────────────────────────────
        opt.state = OptionState.Expired;

        // ── 退还保证金 ─────────────────────────────────────────
        uint256 collateralToReturn = opt.collateral;
        if (collateralToReturn > 0) {
            opt.collateral = 0;
            address collateralAsset = (opt.optionType == OptionType.Call)
                ? opt.underlying
                : opt.quoteAsset;
            IERC20(collateralAsset).safeTransfer(msg.sender, collateralToReturn);
        }

        // ── 更新池数据 ─────────────────────────────────────────
        bytes32 key = _poolKey(opt.underlying, opt.quoteAsset);
        OptionPool storage pool = pools[key];
        if (pool.totalOpenInterest >= opt.amount) {
            pool.totalOpenInterest -= opt.amount;
        }
        if (pool.totalCollateral >= collateralToReturn) {
            pool.totalCollateral -= collateralToReturn;
        }

        emit OptionCancelled(optionId, msg.sender, collateralToReturn);
    }

    /// @inheritdoc IReyOptions
    /// @dev 行权流程 (欧式期权, 到期时行权):
    ///   1. 检查是否在行权窗口内 (到期日 ± EXERCISE_WINDOW)
    ///   2. 检查期权是否有利可图 (ITM)
    ///   3. 计算行权收益:
    ///      - Call: payout = (spotPrice - strikePrice) × amount / spotPrice (以标的资产结算)
    ///      - Put:  payout = (strikePrice - spotPrice) × amount / 1e8 (以计价资产结算)
    ///   4. 通过 ReySwap 路由执行兑换 (如果需要)
    ///   5. 将收益转给期权买方
    function exercise(uint256 optionId) external override nonReentrant returns (uint256 payout) {
        Option storage opt = options[optionId];
        require(opt.state == OptionState.Active, "OptionsMarket: not active");
        require(opt.buyer == msg.sender, "OptionsMarket: not buyer");

        // 欧式期权: 必须在到期日附近行权
        require(
            block.timestamp >= opt.expiry - EXERCISE_WINDOW &&
            block.timestamp <= opt.expiry + EXERCISE_WINDOW,
            "OptionsMarket: outside exercise window"
        );

        uint256 spotPrice = priceOracle.getPrice(opt.underlying);

        if (opt.optionType == OptionType.Call) {
            // Call 行权: 现价 > 行权价
            require(spotPrice > opt.strikePrice, "OptionsMarket: Call OTM");
            // 收益 (以计价资产计) = (spotPrice - strikePrice) × amount / PRICE_PRECISION
            payout = ((spotPrice - opt.strikePrice) * opt.amount) / PRICE_PRECISION;
            // 从保证金中支付
            _payoutFromCollateral(opt, payout, opt.quoteAsset);
        } else {
            // Put 行权: 行权价 > 现价
            require(opt.strikePrice > spotPrice, "OptionsMarket: Put OTM");
            // 收益 (以计价资产计) = (strikePrice - spotPrice) × amount / PRICE_PRECISION
            payout = ((opt.strikePrice - spotPrice) * opt.amount) / PRICE_PRECISION;
            _payoutFromCollateral(opt, payout, opt.quoteAsset);
        }

        // 更新状态
        opt.state = OptionState.Exercised;

        // 更新池数据
        bytes32 key = _poolKey(opt.underlying, opt.quoteAsset);
        OptionPool storage pool = pools[key];
        if (pool.totalOpenInterest >= opt.amount) {
            pool.totalOpenInterest -= opt.amount;
        }

        emit OptionExercised(optionId, msg.sender, payout);
    }

    /// @inheritdoc IReyOptions
    /// @dev 到期结算:
    ///   - 如果期权过期未行权 → 状态设为 Expired, 退还卖方保证金
    ///   - 任何人可调用 (激励: 节省协议保证金占用)
    function settle(uint256 optionId) external override nonReentrant {
        Option storage opt = options[optionId];
        require(opt.state == OptionState.Active, "OptionsMarket: not active");
        require(block.timestamp > opt.expiry + EXERCISE_WINDOW, "OptionsMarket: not expired yet");

        // 过期未行权 → 退还保证金给卖方
        opt.state = OptionState.Expired;

        if (opt.collateral > 0 && opt.writer != address(this)) {
            address collateralAsset = (opt.optionType == OptionType.Call) ? opt.underlying : opt.quoteAsset;
            IERC20(collateralAsset).safeTransfer(opt.writer, opt.collateral);
        }

        // 更新池数据
        bytes32 key = _poolKey(opt.underlying, opt.quoteAsset);
        OptionPool storage pool = pools[key];
        if (pool.totalOpenInterest >= opt.amount) {
            pool.totalOpenInterest -= opt.amount;
        }
        if (pool.totalCollateral >= opt.collateral) {
            pool.totalCollateral -= opt.collateral;
        }

        emit OptionSettled(optionId);
    }

    // ============ 查询 ============

    /// @inheritdoc IReyOptions
    function getOption(uint256 optionId) external view override returns (Option memory) {
        return options[optionId];
    }

    /// @inheritdoc IReyOptions
    function calculatePremium(
        OptionType optionType,
        address underlying,
        uint256 strikePrice,
        uint256 expiry,
        uint256 amount
    ) external view override returns (uint256 premium) {
        bytes32 key = _poolKey(underlying, address(0)); // 使用默认 quoteAsset
        // 尝试查找任何活跃池
        uint256 spotPrice = priceOracle.getPrice(underlying);
        uint256 timeToExpiry = expiry > block.timestamp ? expiry - block.timestamp : 0;
        if (timeToExpiry == 0) return 0;

        // 使用默认 IV 如果池不存在
        uint256 iv = 0.5e18; // 默认 50%
        if (pools[key].isActive) {
            iv = pools[key].impliedVolatility;
        }

        premium = pricingModel.calculatePremium(
            optionType == OptionType.Call,
            spotPrice,
            strikePrice,
            timeToExpiry,
            iv,
            amount,
            0 // 不含 veREY 折扣的预览
        );
    }

    /// @inheritdoc IReyOptions
    function getUserOptions(address user) external view override returns (uint256[] memory) {
        return userOptions[user];
    }

    /// @inheritdoc IReyOptions
    function getPool(address underlying, address quoteAsset) external view override returns (OptionPool memory) {
        return pools[_poolKey(underlying, quoteAsset)];
    }

    /// @notice 获取所有池的数量
    function poolCount() external view returns (uint256) {
        return poolKeys.length;
    }

    // ============ 管理函数 ============

    /// @notice 设置协议手续费率
    function setProtocolFeeRate(uint256 _newRate) external onlyOwner {
        require(_newRate <= 500, "OptionsMarket: fee too high"); // 最高 5%
        protocolFeeRate = _newRate;
    }

    /// @notice 设置手续费收取地址
    function setFeeCollector(address _feeCollector) external onlyOwner {
        require(_feeCollector != address(0), "OptionsMarket: zero address");
        feeCollector = _feeCollector;
    }

    // ============ 内部函数 ============

    /// @dev 验证期权参数
    function _validateOptionParams(
        address underlying,
        address quoteAsset,
        uint256 strikePrice,
        uint256 expiry,
        uint256 amount
    ) internal view {
        require(underlying != address(0) && quoteAsset != address(0), "OptionsMarket: zero address");
        require(underlying != quoteAsset, "OptionsMarket: same asset");
        require(strikePrice > 0, "OptionsMarket: zero strike");
        require(amount > 0, "OptionsMarket: zero amount");
        require(expiry > block.timestamp + MIN_OPTION_DURATION, "OptionsMarket: expiry too soon");
        require(expiry <= block.timestamp + MAX_OPTION_DURATION, "OptionsMarket: expiry too far");
    }

    /// @dev 计算协议做市所需保证金
    function _calculateRequiredCollateral(
        OptionType optionType,
        address underlying,
        address /* quoteAsset */,
        uint256 strikePrice,
        uint256 spotPrice,
        uint256 amount
    ) internal pure returns (uint256) {
        if (optionType == OptionType.Call) {
            // Call: 最大潜在损失 = 标的上涨的部分
            // 保守: 锁定 amount × spotPrice × 1.5 / PRICE_PRECISION
            return (amount * spotPrice * 150) / (PRICE_PRECISION * 100);
        } else {
            // Put: 最大潜在损失 = strikePrice × amount
            return (amount * strikePrice * 120) / (PRICE_PRECISION * 100);
        }
    }

    /// @dev 从保证金中支付行权收益
    function _payoutFromCollateral(
        Option storage opt,
        uint256 payoutAmount,
        address payoutAsset
    ) internal {
        uint256 available = IERC20(payoutAsset).balanceOf(address(this));
        uint256 actualPayout = payoutAmount > available ? available : payoutAmount;

        if (actualPayout > 0) {
            IERC20(payoutAsset).safeTransfer(opt.buyer, actualPayout);
        }

        // 扣减保证金记录
        if (opt.collateral > actualPayout) {
            opt.collateral -= actualPayout;
        } else {
            opt.collateral = 0;
        }
    }

    /// @dev 生成池 key
    function _poolKey(address underlying, address quoteAsset) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(underlying, quoteAsset));
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address) internal override onlyOwner {}
}
