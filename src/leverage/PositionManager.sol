// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "../interfaces/IReyLeverage.sol";
import "../interfaces/IPriceOracle.sol";
import "./LeverageTiers.sol";

/// @title PositionManager - 头寸管理器
/// @notice 管理所有杠杆头寸的生命周期: 创建、跟踪、更新、关闭
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 职责:
///   1. 头寸存储: 维护所有杠杆头寸的注册表
///   2. 头寸查询: 提供用户头寸概览和健康度监控
///   3. 清算标记: 识别需要清算的头寸
///   4. 头寸修改: 支持追加保证金、部分平仓
///
/// 头寸状态机:
///   Created → Active → (PartialClose) → Closed
///                   ↘ Liquidated
contract PositionManager is UUPSUpgradeable, OwnableUpgradeable, ReentrancyGuard {
    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;
    /// @notice 清算阈值: 净值低于初始保证金的 10%
    uint256 public constant LIQUIDATION_THRESHOLD = 1000; // 10% in bps

    // ============ 状态变量 ============

    /// @notice LeverageEngine 地址 (唯一可以创建/修改头寸)
    address public leverageEngine;
    /// @notice 价格预言机
    IPriceOracle public priceOracle;
    /// @notice 等级管理
    LeverageTiers public leverageTiers;

    /// @notice 头寸计数器
    uint256 public nextPositionId;
    /// @notice 头寸 ID → 头寸数据
    mapping(uint256 => IReyLeverage.Position) public positions;
    /// @notice 用户 → 头寸 ID 列表
    mapping(address => uint256[]) public userPositionIds;
    /// @notice 活跃头寸 ID 列表
    uint256[] public activePositionIds;

    // ============ 事件 ============

    event PositionCreated(
        uint256 indexed positionId,
        address indexed owner,
        IReyLeverage.PositionType posType,
        uint256 principal,
        uint256 leverage
    );
    event PositionClosed(uint256 indexed positionId, uint256 returnAmount);
    event PositionLiquidated(uint256 indexed positionId, address liquidator, uint256 penalty);
    event MarginAdded(uint256 indexed positionId, uint256 additionalAmount);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 修饰符 ============

    modifier onlyEngine() {
        require(msg.sender == leverageEngine, "PositionManager: only engine");
        _;
    }

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化
    /// @param _priceOracle   价格预言机
    /// @param _leverageTiers 等级管理合约
    /// @param _owner         合约所有者
    function initialize(
        address _priceOracle,
        address _leverageTiers,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(_priceOracle != address(0) && _leverageTiers != address(0),
                "PositionManager: zero address");

        priceOracle = IPriceOracle(_priceOracle);
        leverageTiers = LeverageTiers(_leverageTiers);
        nextPositionId = 1; // 从 1 开始
    }

    /// @notice 设置 LeverageEngine 地址
    function setLeverageEngine(address _engine) external onlyOwner {
        require(_engine != address(0), "PositionManager: zero address");
        leverageEngine = _engine;
    }

    // ============ 头寸操作 (仅 LeverageEngine) ============

    /// @notice 创建新头寸
    /// @return positionId 新头寸 ID
    function createPosition(
        address owner_,
        IReyLeverage.PositionType posType,
        address collateral,
        address debt,
        uint256 principal,
        uint256 leveragedAmount,
        uint256 leverage
    ) external onlyEngine returns (uint256 positionId) {
        positionId = nextPositionId++;

        positions[positionId] = IReyLeverage.Position({
            owner: owner_,
            posType: posType,
            collateral: collateral,
            debt: debt,
            principal: principal,
            leveragedAmount: leveragedAmount,
            leverage: leverage,
            openTime: block.timestamp,
            isActive: true
        });

        userPositionIds[owner_].push(positionId);
        activePositionIds.push(positionId);

        emit PositionCreated(positionId, owner_, posType, principal, leverage);
    }

    /// @notice 关闭头寸
    function closePosition(uint256 positionId, uint256 returnAmount) external onlyEngine {
        IReyLeverage.Position storage pos = positions[positionId];
        require(pos.isActive, "PositionManager: position not active");

        pos.isActive = false;
        _removeFromActiveList(positionId);

        emit PositionClosed(positionId, returnAmount);
    }

    /// @notice 标记头寸为已清算
    function liquidatePosition(uint256 positionId, address liquidator, uint256 penalty) external onlyEngine {
        IReyLeverage.Position storage pos = positions[positionId];
        require(pos.isActive, "PositionManager: position not active");

        pos.isActive = false;
        _removeFromActiveList(positionId);

        emit PositionLiquidated(positionId, liquidator, penalty);
    }

    /// @notice 追加保证金
    function addMargin(uint256 positionId, uint256 additionalAmount) external onlyEngine {
        IReyLeverage.Position storage pos = positions[positionId];
        require(pos.isActive, "PositionManager: position not active");

        pos.principal += additionalAmount;
        pos.leveragedAmount += additionalAmount;
        // 杠杆倍数降低 (更安全)
        pos.leverage = (pos.leveragedAmount * PRECISION) / pos.principal;

        emit MarginAdded(positionId, additionalAmount);
    }

    // ============ 查询 ============

    /// @notice 获取头寸信息
    function getPosition(uint256 positionId) external view returns (IReyLeverage.Position memory) {
        return positions[positionId];
    }

    /// @notice 获取用户的所有头寸 ID
    function getUserPositions(address user) external view returns (uint256[] memory) {
        return userPositionIds[user];
    }

    /// @notice 获取用户的活跃头寸数量
    function getUserActivePositionCount(address user) external view returns (uint256) {
        uint256[] memory ids = userPositionIds[user];
        uint256 count = 0;
        for (uint256 i = 0; i < ids.length; i++) {
            if (positions[ids[i]].isActive) count++;
        }
        return count;
    }

    /// @notice 获取所有活跃头寸 ID
    function getActivePositions() external view returns (uint256[] memory) {
        return activePositionIds;
    }

    /// @notice 获取活跃头寸数量
    function activePositionCount() external view returns (uint256) {
        return activePositionIds.length;
    }

    /// @notice 估算头寸当前价值 (底层资产)
    /// @param positionId 头寸 ID
    /// @return value 当前价值
    function getPositionValue(uint256 positionId) external view returns (uint256 value) {
        IReyLeverage.Position memory pos = positions[positionId];
        if (!pos.isActive) return 0;

        uint256 collateralPrice = priceOracle.getPrice(pos.collateral);
        value = (pos.leveragedAmount * collateralPrice) / 1e8;
    }

    /// @notice 检查头寸是否可被清算
    /// @dev 简化: 如果当前价值 < 初始价值的 10%, 则可清算
    function isLiquidatable(uint256 positionId) external view returns (bool) {
        IReyLeverage.Position memory pos = positions[positionId];
        if (!pos.isActive) return false;

        uint256 currentCollateralPrice = priceOracle.getPrice(pos.collateral);
        uint256 currentDebtPrice = priceOracle.getPrice(pos.debt);

        // 简化的净值计算
        uint256 collateralValue = (pos.leveragedAmount * currentCollateralPrice) / 1e8;
        uint256 debtValue = ((pos.leveragedAmount - pos.principal) * currentDebtPrice) / 1e8;

        if (collateralValue <= debtValue) return true;

        uint256 equity = collateralValue - debtValue;
        uint256 principalValue = (pos.principal * currentCollateralPrice) / 1e8;

        // 净值低于初始本金的清算阈值比例
        return equity < (principalValue * LIQUIDATION_THRESHOLD) / 10000;
    }

    // ============ 内部函数 ============

    /// @dev 从活跃列表中移除头寸
    function _removeFromActiveList(uint256 positionId) internal {
        uint256 len = activePositionIds.length;
        for (uint256 i = 0; i < len; i++) {
            if (activePositionIds[i] == positionId) {
                activePositionIds[i] = activePositionIds[len - 1];
                activePositionIds.pop();
                break;
            }
        }
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
