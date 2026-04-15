// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "./BaseVault.sol";

/// @title StrategyManager - 策略管理器
/// @notice 管理金库策略的注册、评估、资金再平衡与收益汇报
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 职责:
///   1. 审批策略: 新策略须经 DAO 投票后由 owner 注册
///   2. 资金分配: 根据策略权重自动分配/回收金库资金
///   3. 收益汇报: 定期从策略拉取收益(harvest)并更新金库总资产
///   4. 紧急回收: 紧急情况下一键从所有策略回收资金
///
/// 策略生命周期:
///   注册 → 激活 → 分配资金 → 收益汇报(循环) → 回收资金 → 注销
contract StrategyManager is
    UUPSUpgradeable,
    OwnableUpgradeable,
    ReentrancyGuard
{
    // ============ 数据结构 ============

    /// @notice 策略注册信息
    struct StrategyInfo {
        address vault; // 所属金库
        uint256 allocationBps; // 目标分配比例 (基点, 如 5000 = 50%)
        bool isActive; // 是否激活
        uint256 lastHarvestTime; // 上次收割时间
        uint256 totalGain; // 累计收益
        uint256 totalLoss; // 累计亏损
    }

    // ============ 状态变量 ============

    /// @notice 策略 → 策略信息
    mapping(address => StrategyInfo) public strategyInfo;
    /// @notice 金库 → 策略列表
    mapping(address => address[]) public vaultStrategies;
    /// @notice 所有注册策略
    address[] public allStrategies;

    /// @notice 最小收割间隔 (防止频繁 harvest 浪费 gas)
    uint256 public minHarvestInterval;

    // ============ 事件 ============

    event StrategyRegistered(
        address indexed strategy,
        address indexed vault,
        uint256 allocationBps
    );
    event StrategyDeactivated(address indexed strategy);
    event StrategyAllocationUpdated(
        address indexed strategy,
        uint256 newAllocationBps
    );
    event Harvested(address indexed strategy, uint256 gain, uint256 loss);
    event EmergencyRecall(address indexed vault, uint256 totalRecalled);
    event FundsRebalanced(address indexed vault);

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化策略管理器
    /// @param _minHarvestInterval 最小收割间隔 (秒)
    /// @param _owner              合约所有者
    function initialize(
        uint256 _minHarvestInterval,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);
        minHarvestInterval = _minHarvestInterval;
    }

    // ============ 策略注册 ============

    /// @notice 注册新策略到指定金库
    /// @param strategy      策略合约地址
    /// @param vault         所属金库地址
    /// @param allocationBps 目标分配比例 (基点)
    function registerStrategy(
        address strategy,
        address vault,
        uint256 allocationBps
    ) external onlyOwner {
        require(
            strategy != address(0) && vault != address(0),
            "StrategyManager: zero address"
        );
        require(
            !strategyInfo[strategy].isActive,
            "StrategyManager: strategy already active"
        );
        require(allocationBps <= 10000, "StrategyManager: allocation > 100%");

        // 验证金库策略分配总和不超 100%
        _validateTotalAllocation(vault, allocationBps);

        strategyInfo[strategy] = StrategyInfo({
            vault: vault,
            allocationBps: allocationBps,
            isActive: true,
            lastHarvestTime: block.timestamp,
            totalGain: 0,
            totalLoss: 0
        });

        vaultStrategies[vault].push(strategy);
        allStrategies.push(strategy);

        // 在金库中注册策略
        BaseVault(vault).addStrategy(strategy);

        emit StrategyRegistered(strategy, vault, allocationBps);
    }

    /// @notice 停用策略 (保留记录但不再分配新资金)
    function deactivateStrategy(address strategy) external onlyOwner {
        require(
            strategyInfo[strategy].isActive,
            "StrategyManager: strategy not active"
        );
        strategyInfo[strategy].isActive = false;
        emit StrategyDeactivated(strategy);
    }

    /// @notice 更新策略的目标分配比例
    function updateAllocation(
        address strategy,
        uint256 newAllocationBps
    ) external onlyOwner {
        StrategyInfo storage info = strategyInfo[strategy];
        require(info.isActive, "StrategyManager: strategy not active");
        require(
            newAllocationBps <= 10000,
            "StrategyManager: allocation > 100%"
        );

        // 验证更新后的总分配不超 100%
        _validateTotalAllocationUpdate(info.vault, strategy, newAllocationBps);

        info.allocationBps = newAllocationBps;
        emit StrategyAllocationUpdated(strategy, newAllocationBps);
    }

    // ============ 收割与再平衡 ============

    /// @notice 收割策略利润 (任何人可调用，激励节省 gas)
    /// @dev 调用策略的 harvest() → 策略返回 (gain, loss) → 汇报给金库
    function harvest(address strategy) external nonReentrant {
        StrategyInfo storage info = strategyInfo[strategy];
        require(info.isActive, "StrategyManager: strategy not active");
        require(
            block.timestamp >= info.lastHarvestTime + minHarvestInterval,
            "StrategyManager: harvest too frequent"
        );

        info.lastHarvestTime = block.timestamp;

        // 调用策略的 harvest 函数
        (bool success, bytes memory data) = strategy.call(
            abi.encodeWithSignature("harvest()")
        );
        require(success, "StrategyManager: harvest failed");
        (uint256 gain, uint256 loss) = abi.decode(data, (uint256, uint256));

        info.totalGain += gain;
        info.totalLoss += loss;

        // 向金库汇报收益/亏损
        BaseVault(info.vault).reportYield(strategy, gain, loss);

        emit Harvested(strategy, gain, loss);
    }

    /// @notice 对金库执行再平衡：按策略权重重新分配资金
    /// @dev 简化实现 — 仅将多余闲置资金补充到未满配的策略
    function rebalance(address vault) external onlyOwner nonReentrant {
        address[] memory strats = vaultStrategies[vault];
        uint256 totalAssets = BaseVault(vault).totalAssets();
        uint256 idle = BaseVault(vault).idleAssets();

        for (uint256 i = 0; i < strats.length; i++) {
            StrategyInfo memory info = strategyInfo[strats[i]];
            if (!info.isActive) continue;

            // 目标分配量
            uint256 targetAmount = (totalAssets * info.allocationBps) / 10000;
            uint256 currentAlloc = BaseVault(vault).strategyAllocation(
                strats[i]
            );

            if (currentAlloc < targetAmount && idle > 0) {
                uint256 toAllocate = targetAmount - currentAlloc;
                if (toAllocate > idle) toAllocate = idle;
                BaseVault(vault).allocateToStrategy(strats[i], toAllocate);
                idle -= toAllocate;
            } else if (idle == 0) {
                break;
            }
        }

        emit FundsRebalanced(vault);
    }

    /// @notice 紧急: 从金库的所有策略回收全部资金
    function emergencyRecallAll(address vault) external onlyOwner nonReentrant {
        address[] memory strats = vaultStrategies[vault];
        uint256 totalRecalled = 0;

        for (uint256 i = 0; i < strats.length; i++) {
            uint256 allocated = BaseVault(vault).strategyAllocation(strats[i]);
            if (allocated > 0) {
                BaseVault(vault).recallFromStrategy(strats[i], allocated);
                totalRecalled += allocated;
            }
        }

        emit EmergencyRecall(vault, totalRecalled);
    }

    // ============ 查询 ============

    /// @notice 获取金库的所有策略
    function getVaultStrategies(
        address vault
    ) external view returns (address[] memory) {
        return vaultStrategies[vault];
    }

    /// @notice 获取所有注册策略数量
    function totalStrategies() external view returns (uint256) {
        return allStrategies.length;
    }

    /// @notice 更新最小收割间隔
    function setMinHarvestInterval(uint256 _interval) external onlyOwner {
        minHarvestInterval = _interval;
    }

    // ============ 内部函数 ============

    /// @dev 验证新增策略后，同一金库策略的总 allocationBps 不超过 10000
    function _validateTotalAllocation(
        address vault,
        uint256 newBps
    ) internal view {
        address[] memory strats = vaultStrategies[vault];
        uint256 total = newBps;
        for (uint256 i = 0; i < strats.length; i++) {
            if (strategyInfo[strats[i]].isActive) {
                total += strategyInfo[strats[i]].allocationBps;
            }
        }
        require(
            total <= 10000,
            "StrategyManager: total allocation exceeds 100%"
        );
    }

    /// @dev 验证更新策略分配后总 allocationBps 不超过 10000
    function _validateTotalAllocationUpdate(
        address vault,
        address excludeStrategy,
        uint256 newBps
    ) internal view {
        address[] memory strats = vaultStrategies[vault];
        uint256 total = newBps;
        for (uint256 i = 0; i < strats.length; i++) {
            if (
                strats[i] != excludeStrategy && strategyInfo[strats[i]].isActive
            ) {
                total += strategyInfo[strats[i]].allocationBps;
            }
        }
        require(
            total <= 10000,
            "StrategyManager: total allocation exceeds 100%"
        );
    }

    // ============ 升级授权 ============

    function _authorizeUpgrade(address) internal override onlyOwner {}
}
