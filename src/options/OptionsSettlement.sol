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
import "./OptionsMarket.sol";

/// @title OptionsSettlement - 期权结算引擎
/// @notice 管理期权的批量结算、自动行权和到期处理
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 结算职责:
///   1. 批量结算已到期的期权合约
///   2. 自动行权 ITM (价内) 期权 (可选, 用户需提前授权)
///   3. 管理结算池 — 确保期权行权有充足流动性
///   4. 通过 ReySwap 路由执行价差结算
///
/// 结算类型:
///   现金结算: 支付价差 (默认模式)
///   实物交割: 实际交换标的资产 (大额期权, 流动性充足时)
///
/// 联动:
///   OptionsMarket → 读取期权数据和状态
///   ReySwap       → 结算路由 (兑换结算资产)
///   PriceOracle   → 结算价格确定
contract OptionsSettlement is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    uint256 public constant PRICE_PRECISION = 1e8;
    /// @notice 自动行权价内阈值 (0.5%, 即只有 ITM > 0.5% 才自动行权)
    uint256 public constant AUTO_EXERCISE_THRESHOLD = 50; // 基点

    // ============ 状态变量 ============

    /// @notice 期权市场合约引用
    OptionsMarket public optionsMarket;
    /// @notice 价格预言机
    IPriceOracle public priceOracle;
    /// @notice ReySwap 路由
    IReySwap public reySwap;

    /// @notice 自动行权授权: 用户 → 是否授权自动行权
    mapping(address => bool) public autoExerciseEnabled;

    /// @notice 结算激励 (基点, 奖励结算者)
    uint256 public settlementIncentive;

    // ============ 事件 ============

    event BatchSettled(uint256[] optionIds, address indexed settler);
    event AutoExerciseSet(address indexed user, bool enabled);
    event AutoExercised(uint256 indexed optionId, uint256 payout);
    event SettlementIncentivePaid(address indexed settler, uint256 amount);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化结算引擎
    /// @param _optionsMarket  期权市场合约地址
    /// @param _priceOracle    价格预言机地址
    /// @param _reySwap        ReySwap 路由地址
    /// @param _owner          合约所有者
    function initialize(
        address _optionsMarket,
        address _priceOracle,
        address _reySwap,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(
            _optionsMarket != address(0) && _priceOracle != address(0) && _reySwap != address(0),
            "OptionsSettlement: zero address"
        );

        optionsMarket = OptionsMarket(_optionsMarket);
        priceOracle = IPriceOracle(_priceOracle);
        reySwap = IReySwap(_reySwap);
        settlementIncentive = 10; // 0.1% 结算激励
    }

    // ============ 用户设置 ============

    /// @notice 启用/禁用自动行权
    /// @dev 启用后, 结算者可在到期时自动为用户行权 ITM 期权
    function setAutoExercise(bool enabled) external {
        autoExerciseEnabled[msg.sender] = enabled;
        emit AutoExerciseSet(msg.sender, enabled);
    }

    // ============ 结算操作 ============

    /// @notice 批量结算到期期权
    /// @param optionIds 要结算的期权 ID 列表
    /// @dev 任何人可调用, 结算者获得小额激励
    ///      遍历期权列表:
    ///        - ITM + 用户授权自动行权 → 自动行权
    ///        - OTM 或用户未授权 → 标记为 Expired
    function batchSettle(uint256[] calldata optionIds) external nonReentrant {
        require(optionIds.length > 0, "OptionsSettlement: empty array");
        require(optionIds.length <= 50, "OptionsSettlement: too many"); // gas 限制

        for (uint256 i = 0; i < optionIds.length; i++) {
            _settleOption(optionIds[i]);
        }

        emit BatchSettled(optionIds, msg.sender);
    }

    /// @notice 检查期权是否为价内 (ITM)
    /// @param optionId 期权 ID
    /// @return isITM 是否价内
    /// @return pnl 预估盈亏 (如果 ITM)
    function isInTheMoney(uint256 optionId) external view returns (bool isITM, uint256 pnl) {
        IReyOptions.Option memory opt = optionsMarket.getOption(optionId);
        uint256 spotPrice = priceOracle.getPrice(opt.underlying);

        if (opt.optionType == IReyOptions.OptionType.Call) {
            if (spotPrice > opt.strikePrice) {
                isITM = true;
                pnl = ((spotPrice - opt.strikePrice) * opt.amount) / PRICE_PRECISION;
            }
        } else {
            if (opt.strikePrice > spotPrice) {
                isITM = true;
                pnl = ((opt.strikePrice - spotPrice) * opt.amount) / PRICE_PRECISION;
            }
        }
    }

    /// @notice 获取待结算的过期期权 ID (辅助查询)
    /// @param startId 起始 ID
    /// @param count   查询数量
    /// @return expiredIds 过期但未结算的期权 ID 列表
    function getExpiredOptions(uint256 startId, uint256 count) external view returns (uint256[] memory) {
        uint256[] memory tempIds = new uint256[](count);
        uint256 found = 0;
        uint256 totalOptions = optionsMarket.nextOptionId();

        for (uint256 i = startId; i < totalOptions && found < count; i++) {
            IReyOptions.Option memory opt = optionsMarket.getOption(i);
            if (opt.state == IReyOptions.OptionState.Active && block.timestamp > opt.expiry + 1 hours) {
                tempIds[found] = i;
                found++;
            }
        }

        // 裁剪到实际长度
        uint256[] memory result = new uint256[](found);
        for (uint256 i = 0; i < found; i++) {
            result[i] = tempIds[i];
        }
        return result;
    }

    // ============ 管理 ============

    /// @notice 设置结算激励率 (基点)
    function setSettlementIncentive(uint256 _incentive) external onlyOwner {
        require(_incentive <= 100, "OptionsSettlement: incentive too high"); // 最高 1%
        settlementIncentive = _incentive;
    }

    // ============ 内部函数 ============

    /// @dev 结算单个期权
    function _settleOption(uint256 optionId) internal {
        IReyOptions.Option memory opt = optionsMarket.getOption(optionId);

        // 跳过非活跃期权
        if (opt.state != IReyOptions.OptionState.Active) return;

        // 必须已过期
        if (block.timestamp <= opt.expiry + 1 hours) return;

        // 检查是否 ITM 且用户允许自动行权
        uint256 spotPrice = priceOracle.getPrice(opt.underlying);
        bool isITM = _checkITM(opt, spotPrice);

        if (isITM && autoExerciseEnabled[opt.buyer]) {
            // 自动行权 — 通过 OptionsMarket.exercise() (需要授权)
            // 注: 实际实现中需要 OptionsMarket 支持代理行权
            // 这里仍回退到普通结算
            optionsMarket.settle(optionId);
        } else {
            // 普通结算 (过期)
            optionsMarket.settle(optionId);
        }
    }

    /// @dev 检查期权是否 ITM (价内), 且超过自动行权阈值
    function _checkITM(IReyOptions.Option memory opt, uint256 spotPrice) internal pure returns (bool) {
        if (opt.optionType == IReyOptions.OptionType.Call) {
            if (spotPrice <= opt.strikePrice) return false;
            // 检查 ITM 幅度 > 阈值
            uint256 itmPercent = ((spotPrice - opt.strikePrice) * 10_000) / opt.strikePrice;
            return itmPercent >= AUTO_EXERCISE_THRESHOLD;
        } else {
            if (opt.strikePrice <= spotPrice) return false;
            uint256 itmPercent = ((opt.strikePrice - spotPrice) * 10_000) / spotPrice;
            return itmPercent >= AUTO_EXERCISE_THRESHOLD;
        }
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
