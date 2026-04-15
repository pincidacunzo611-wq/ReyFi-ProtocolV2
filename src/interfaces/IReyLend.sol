// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IReyLend - 借贷市场接口（Phase 2 预定义）
/// @notice Aave 式超额抵押借贷 + 动态利率模型
/// @dev Phase 2 实现，此处仅定义接口供其他模块引用
interface IReyLend {
    // ============ 存取操作 ============

    /// @notice 存入资产获得 rToken
    /// @param asset      存入的资产地址
    /// @param amount     存入数量
    /// @param onBehalfOf 受益人地址
    function deposit(address asset, uint256 amount, address onBehalfOf) external;

    /// @notice 提取存款（销毁 rToken）
    /// @param asset  提取的资产地址
    /// @param amount 提取数量（type(uint256).max 表示全部提取）
    /// @param to     接收地址
    /// @return 实际提取的数量
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);

    // ============ 借还操作 ============

    /// @notice 借款
    /// @param asset      借入的资产地址
    /// @param amount     借入数量
    /// @param onBehalfOf 借款人地址
    function borrow(address asset, uint256 amount, address onBehalfOf) external;

    /// @notice 还款
    /// @param asset      偿还的资产地址
    /// @param amount     偿还数量（type(uint256).max 表示全部还清）
    /// @param onBehalfOf 借款人地址
    /// @return 实际偿还的数量
    function repay(address asset, uint256 amount, address onBehalfOf) external returns (uint256);

    // ============ 查询操作 ============

    /// @notice 获取用户健康因子（18 位精度，< 1e18 可被清算）
    /// @param user 用户地址
    /// @return 健康因子
    function getHealthFactor(address user) external view returns (uint256);

    /// @notice 获取资产的 rToken 地址
    /// @param asset 底层资产地址
    /// @return rToken 地址
    function getRToken(address asset) external view returns (address);

    /// @notice 获取用户在某资产上的存款余额
    /// @param user  用户地址
    /// @param asset 资产地址
    /// @return 存款余额
    function getUserDeposit(address user, address asset) external view returns (uint256);

    /// @notice 获取用户在某资产上的借款余额
    /// @param user  用户地址
    /// @param asset 资产地址
    /// @return 借款余额（含利息）
    function getUserDebt(address user, address asset) external view returns (uint256);
}
