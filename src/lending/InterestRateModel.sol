// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title InterestRateModel - 利率模型
/// @notice Aave 式双斜率利率模型，基于资金利用率
/// @dev 🔀 可替换合约 — 纯计算，LendingPool 通过 setInterestRateModel() 切换
///
/// 利率公式:
///   当 U ≤ U_optimal:
///     borrowRate = baseRate + (U / U_optimal) × slope1
///   当 U > U_optimal:
///     borrowRate = baseRate + slope1 + ((U - U_optimal) / (1 - U_optimal)) × slope2
///
///   supplyRate = borrowRate × U × (1 - reserveFactor)
///
/// 参数含义:
///   U = utilization = totalBorrows / (totalDeposits + totalBorrows)
///   baseRate   = 最低借款利率 (空闲时)
///   slope1     = 利用率在最优值以下的利率斜率 (平缓)
///   slope2     = 利用率超出最优值的利率斜率 (陡峭, 惩罚高利用率)
///   U_optimal  = 最优利用率 (利率曲线拐点)
contract InterestRateModel {
    // ============ 常量 ============

    uint256 public constant PRECISION = 1e18;   // 18 位精度
    uint256 public constant SECONDS_PER_YEAR = 365 days;

    // ============ 不可变参数 ============

    /// @notice 最优利用率 (如 0.8e18 = 80%)
    uint256 public immutable optimalUtilization;
    /// @notice 基础年利率 (如 0.02e18 = 2%)
    uint256 public immutable baseRate;
    /// @notice 低段斜率 (如 0.04e18 = 4%)
    uint256 public immutable slope1;
    /// @notice 高段斜率 (如 0.75e18 = 75%)
    uint256 public immutable slope2;

    // ============ 构造函数 ============

    /// @param _optimalUtilization 最优利用率 (1e18 精度)
    /// @param _baseRate           基础年利率 (1e18 精度)
    /// @param _slope1             低段斜率 (1e18 精度)
    /// @param _slope2             高段斜率 (1e18 精度)
    constructor(
        uint256 _optimalUtilization,
        uint256 _baseRate,
        uint256 _slope1,
        uint256 _slope2
    ) {
        require(_optimalUtilization > 0 && _optimalUtilization < PRECISION, "IRM: invalid optimal");
        optimalUtilization = _optimalUtilization;
        baseRate = _baseRate;
        slope1 = _slope1;
        slope2 = _slope2;
    }

    // ============ 利率计算 ============

    /// @notice 计算当前借款年利率
    /// @param totalDeposits 总存款
    /// @param totalBorrows  总借款
    /// @return 借款年利率 (1e18 精度, 如 0.05e18 = 5%)
    function getBorrowRate(uint256 totalDeposits, uint256 totalBorrows)
        public view returns (uint256)
    {
        uint256 utilization = getUtilization(totalDeposits, totalBorrows);

        if (utilization <= optimalUtilization) {
            // 低段: baseRate + (U / U_optimal) × slope1
            return baseRate + (utilization * slope1) / optimalUtilization;
        } else {
            // 高段: baseRate + slope1 + ((U - U_optimal) / (1 - U_optimal)) × slope2
            uint256 excessUtilization = utilization - optimalUtilization;
            uint256 maxExcess = PRECISION - optimalUtilization;
            return baseRate + slope1 + (excessUtilization * slope2) / maxExcess;
        }
    }

    /// @notice 计算当前存款年利率
    /// @param totalDeposits 总存款
    /// @param totalBorrows  总借款
    /// @param reserveFactor 储备金率 (基点, 如 1000 = 10%)
    /// @return 存款年利率 (1e18 精度)
    function getSupplyRate(uint256 totalDeposits, uint256 totalBorrows, uint256 reserveFactor)
        external view returns (uint256)
    {
        uint256 borrowRate = getBorrowRate(totalDeposits, totalBorrows);
        uint256 utilization = getUtilization(totalDeposits, totalBorrows);
        // supplyRate = borrowRate × U × (1 - reserveFactor)
        uint256 oneMinusReserve = 10000 - reserveFactor;
        return (borrowRate * utilization * oneMinusReserve) / (PRECISION * 10000);
    }

    /// @notice 计算每秒借款利率（用于利息累积）
    function getBorrowRatePerSecond(uint256 totalDeposits, uint256 totalBorrows)
        external view returns (uint256)
    {
        return getBorrowRate(totalDeposits, totalBorrows) / SECONDS_PER_YEAR;
    }

    /// @notice 计算资金利用率
    /// @return 利用率 (1e18 精度, 如 0.75e18 = 75%)
    function getUtilization(uint256 totalDeposits, uint256 totalBorrows)
        public pure returns (uint256)
    {
        if (totalDeposits == 0 && totalBorrows == 0) return 0;
        uint256 totalLiquidity = totalDeposits + totalBorrows;
        if (totalLiquidity == 0) return 0;
        return (totalBorrows * PRECISION) / totalLiquidity;
    }
}
