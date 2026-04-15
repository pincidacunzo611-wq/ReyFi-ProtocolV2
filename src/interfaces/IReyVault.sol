// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IReyVault - 智能金库接口
/// @notice ERC-4626 风格金库，支持三层风险分级 (稳健/增长/激进) + 策略管理
/// @dev Phase 3 实现
interface IReyVault {
    // ============ 枚举 ============

    /// @notice 金库风险层级
    enum VaultTier {
        Stable,     // 稳健层: APY 3-8%, 无门槛
        Growth,     // 增长层: APY 8-20%, 需 veREY
        Aggressive  // 激进层: APY 20-100%+, 需高 veREY
    }

    // ============ 存取操作 ============

    /// @notice 存入资产获得金库份额 (vToken)
    /// @param assets   存入的底层资产数量
    /// @param receiver 份额接收地址
    /// @return shares  铸造的金库份额数量
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);

    /// @notice 赎回金库份额取回资产
    /// @param shares  销毁的份额数量
    /// @param receiver 资产接收地址
    /// @param owner   份额所有者
    /// @return assets  返还的底层资产数量
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);

    // ============ 查询操作 ============

    /// @notice 获取金库底层资产地址
    function asset() external view returns (address);

    /// @notice 获取金库总资产 (底层资产计)
    function totalAssets() external view returns (uint256);

    /// @notice 将底层资产数量转化为份额数量
    function convertToShares(uint256 assets) external view returns (uint256);

    /// @notice 将份额数量转换为底层资产数量
    function convertToAssets(uint256 shares) external view returns (uint256);

    /// @notice 获取金库风险层级
    function tier() external view returns (VaultTier);

    /// @notice 获取进入本金库所需的最低 veREY 余额
    function minVeREY() external view returns (uint256);
}
