// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IPriceOracle - 统一预言机接口
/// @notice 提供 Chainlink + TWAP 双预言机价格查询
/// @dev 价格统一为 8 位精度（与 Chainlink 一致）
interface IPriceOracle {
    // ============ 价格查询 ============

    /// @notice 获取资产的 USD 价格（8 位精度）
    /// @param asset 资产地址
    /// @return 价格（8 位精度）
    function getPrice(address asset) external view returns (uint256);

    /// @notice 获取价格及其有效性标志
    /// @param asset 资产地址
    /// @return price   价格（8 位精度）
    /// @return isValid 价格是否有效（通过偏差和心跳检查）
    function getPriceWithValidity(address asset) external view returns (uint256 price, bool isValid);

    // ============ 管理操作 ============

    /// @notice 设置资产的 Chainlink 价格源
    /// @param asset        资产地址
    /// @param chainlinkFeed Chainlink 聚合器地址
    function setAssetSource(address asset, address chainlinkFeed) external;
}
