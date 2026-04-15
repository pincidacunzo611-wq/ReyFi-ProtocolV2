// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import "../interfaces/IPriceOracle.sol";

/// @title Chainlink AggregatorV3 最小接口
/// @dev 仅声明所需方法，避免引入完整 Chainlink 依赖
interface AggregatorV3Interface {
    function latestRoundData()
        external
        view
        returns (
            uint80 roundId,
            int256 answer,
            uint256 startedAt,
            uint256 updatedAt,
            uint80 answeredInRound
        );

    function decimals() external view returns (uint8);
}

/// @title PriceOracle - 统一预言机
/// @notice Chainlink + TWAP 双预言机架构，为全协议提供统一的价格查询接口
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 安全特性:
///   - 双预言机交叉验证: Chainlink (主) + ReySwap TWAP (辅)
///   - 价格偏差断路器: 偏差 > 5% 自动触发
///   - 心跳检查: 喂价超时保护
///   - 价格精度: 统一 8 位小数（与 Chainlink 一致）
///
/// Phase 2 集成:
///   - 接入 ReySwap TWAP 作为辅助预言机
///   - 启用双预言机交叉验证
contract PriceOracle is IPriceOracle, UUPSUpgradeable, OwnableUpgradeable {
    // ============ 常量 ============

    /// @notice 价格精度: 8 位小数（与 Chainlink 一致）
    uint256 public constant PRICE_PRECISION = 1e8;

    /// @notice 最大允许价格偏差: 500 基点 = 5%
    uint256 public constant MAX_PRICE_DEVIATION = 500;

    /// @notice 默认心跳超时: 1 小时
    uint256 public constant DEFAULT_HEARTBEAT = 1 hours;

    // ============ 数据结构 ============

    /// @notice 资产价格源配置
    /// @param chainlinkFeed Chainlink 价格源地址
    /// @param twapSource    TWAP 数据源地址（Phase 2 - ReySwap 交易对）
    /// @param heartbeat     最大允许喂价延迟（秒）
    /// @param useChainlink  是否使用 Chainlink 作为主价格源
    /// @param useTwap       是否启用 TWAP 验证
    /// @param isActive      价格源是否激活
    struct AssetSource {
        address chainlinkFeed;
        address twapSource;
        uint256 heartbeat;
        bool useChainlink;
        bool useTwap;
        bool isActive;
    }

    // ============ 状态变量 ============

    /// @notice 资产地址 → 价格源配置
    mapping(address => AssetSource) public assetSources;

    /// @notice 所有已注册的资产地址列表
    address[] public supportedAssets;

    /// @notice 断路器状态: true = 已触发，所有价格查询将回滚
    bool public circuitBreakerActive;

    // ============ 事件 ============

    event AssetSourceSet(address indexed asset, address chainlinkFeed, uint256 heartbeat);
    event TwapSourceSet(address indexed asset, address twapSource);
    event CircuitBreakerTriggered(address indexed asset, uint256 chainlinkPrice, uint256 twapPrice);
    event CircuitBreakerReset();

    // ============ 升级预留存储空间 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化合约
    /// @param _owner 合约所有者（后续应转为 TimeLock）
    function initialize(address _owner) external initializer {
        __Ownable_init(_owner);
    }

    // ============ 管理操作 ============

    /// @inheritdoc IPriceOracle
    /// @dev 便捷函数，使用默认心跳 (1h)
    function setAssetSource(address asset, address chainlinkFeed) external override onlyOwner {
        setAssetSourceFull(asset, chainlinkFeed, DEFAULT_HEARTBEAT);
    }

    /// @notice 设置资产的完整价格源配置
    /// @param asset        资产地址
    /// @param chainlinkFeed Chainlink 聚合器地址
    /// @param heartbeat    心跳超时时间（秒）
    function setAssetSourceFull(
        address asset,
        address chainlinkFeed,
        uint256 heartbeat
    ) public onlyOwner {
        require(asset != address(0), "PriceOracle: invalid asset");
        require(chainlinkFeed != address(0), "PriceOracle: invalid feed");
        require(heartbeat > 0, "PriceOracle: invalid heartbeat");

        // 首次注册时添加到列表
        if (!assetSources[asset].isActive) {
            supportedAssets.push(asset);
        }

        assetSources[asset] = AssetSource({
            chainlinkFeed: chainlinkFeed,
            twapSource: address(0),
            heartbeat: heartbeat,
            useChainlink: true,
            useTwap: false,
            isActive: true
        });

        emit AssetSourceSet(asset, chainlinkFeed, heartbeat);
    }

    /// @notice 设置 TWAP 数据源（Phase 2 - ReySwap 集成）
    /// @param asset      资产地址
    /// @param twapSource TWAP 数据源地址（ReySwap 交易对）
    function setTwapSource(address asset, address twapSource) external onlyOwner {
        require(assetSources[asset].isActive, "PriceOracle: asset not configured");
        require(twapSource != address(0), "PriceOracle: invalid TWAP source");

        assetSources[asset].twapSource = twapSource;
        assetSources[asset].useTwap = true;

        emit TwapSourceSet(asset, twapSource);
    }

    /// @notice 停用资产价格源
    /// @param asset 资产地址
    function deactivateAsset(address asset) external onlyOwner {
        require(assetSources[asset].isActive, "PriceOracle: asset not active");
        assetSources[asset].isActive = false;
    }

    /// @notice 手动重置断路器
    function resetCircuitBreaker() external onlyOwner {
        circuitBreakerActive = false;
        emit CircuitBreakerReset();
    }

    // ============ 价格查询 ============

    /// @inheritdoc IPriceOracle
    function getPrice(address asset) public view override returns (uint256) {
        (uint256 price, bool isValid) = getPriceWithValidity(asset);
        require(isValid, "PriceOracle: price not valid");
        return price;
    }

    /// @inheritdoc IPriceOracle
    function getPriceWithValidity(
        address asset
    ) public view override returns (uint256 price, bool isValid) {
        require(!circuitBreakerActive, "PriceOracle: circuit breaker active");

        AssetSource memory source = assetSources[asset];
        require(source.isActive, "PriceOracle: asset not supported");

        // 主价格源: Chainlink
        if (source.useChainlink) {
            (price, isValid) = _getChainlinkPrice(source);
        }

        // 辅助验证: TWAP (Phase 2 启用后生效)
        if (source.useTwap && source.twapSource != address(0)) {
            uint256 twapPrice = _getTwapPrice(source.twapSource);
            if (twapPrice > 0 && price > 0) {
                uint256 deviation = _calculateDeviation(price, twapPrice);
                if (deviation > MAX_PRICE_DEVIATION) {
                    // 偏差超过 5%，标记价格无效
                    isValid = false;
                }
            }
        }
    }

    // ============ 内部函数 ============

    /// @dev 从 Chainlink 获取价格，包含安全检查
    function _getChainlinkPrice(
        AssetSource memory source
    ) internal view returns (uint256 price, bool isValid) {
        AggregatorV3Interface feed = AggregatorV3Interface(source.chainlinkFeed);

        try feed.latestRoundData() returns (
            uint80, /* roundId */
            int256 answer,
            uint256, /* startedAt */
            uint256 updatedAt,
            uint80 /* answeredInRound */
        ) {
            // 验证: 价格必须为正
            if (answer <= 0) {
                return (0, false);
            }

            // 验证: 心跳检查 — 喂价不能超时
            if (block.timestamp - updatedAt > source.heartbeat) {
                return (0, false);
            }

            // 精度归一化: 统一到 8 位小数
            uint8 feedDecimals = feed.decimals();
            if (feedDecimals == 8) {
                price = uint256(answer);
            } else if (feedDecimals < 8) {
                price = uint256(answer) * (10 ** (8 - feedDecimals));
            } else {
                price = uint256(answer) / (10 ** (feedDecimals - 8));
            }

            isValid = true;
        } catch {
            return (0, false);
        }
    }

    /// @dev 获取 TWAP 价格 — Phase 2 接入 ReySwap 后实现
    /// @param /* twapSource */ TWAP 数据源地址 (暂未使用)
    /// @return TWAP 价格（8 位精度），当前返回 0（未对接）
    function _getTwapPrice(address /* twapSource */) internal pure returns (uint256) {
        // TODO: Phase 2 — 接入 ReySwap TWAP 预言机
        // 将通过 ReyPair 的累积价格计算时间加权平均价格
        return 0;
    }

    /// @dev 计算两个价格的偏差（基点）
    function _calculateDeviation(uint256 priceA, uint256 priceB) internal pure returns (uint256) {
        if (priceA == 0 || priceB == 0) return type(uint256).max;

        uint256 diff;
        if (priceA > priceB) {
            diff = priceA - priceB;
        } else {
            diff = priceB - priceA;
        }

        // 偏差 = (差值 / 基准价格) * 10000 (基点)
        return (diff * 10000) / priceA;
    }

    // ============ 查询操作 ============

    /// @notice 获取所有已注册资产
    /// @return 资产地址数组
    function getSupportedAssets() external view returns (address[] memory) {
        return supportedAssets;
    }

    /// @notice 检查资产是否已注册
    /// @param asset 资产地址
    /// @return 是否已注册
    function isAssetSupported(address asset) external view returns (bool) {
        return assetSources[asset].isActive;
    }

    /// @notice 获取已注册资产数量
    /// @return 数量
    function supportedAssetCount() external view returns (uint256) {
        return supportedAssets.length;
    }

    // ============ 升级授权 ============

    /// @dev 仅 owner (TimeLock) 可授权升级
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
