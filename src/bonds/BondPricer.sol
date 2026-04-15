// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title BondPricer - 债券定价引擎
/// @notice 纯计算合约，负责债券定价、到期收益计算
/// @dev 🔀 可替换合约 — 无状态，BondFactory 可通过 setBondPricer() 切换新版本
///
/// 核心公式:
///   到期收益 = 本金 × (1 + 年化利率 × 锁定天数 / 365)
///   协议债券折扣价 = REY 市场价 × (1 - discountRate)
///
/// veREY 优先认购:
///   veREY 持有者在热门债券发行时享有优先认购窗口 (前 24 小时)
contract BondPricer {

    // ============ 常量 ============

    /// @notice 基点精度 (10000 = 100%)
    uint256 public constant BASIS_POINTS = 10000;

    /// @notice 一年天数 (用于年化利率计算)
    uint256 public constant DAYS_PER_YEAR = 365;

    /// @notice 计算精度
    uint256 public constant PRECISION = 1e18;

    // ============ 定价计算 ============

    /// @notice 计算债券到期总支付 (本金 + 利息)
    /// @dev    payout = principal × (1 + couponRate/10000 × maturityDays/365)
    ///
    /// 示例: 本金 10000 USDC, 年化 5% (500 bp), 90 天
    ///       payout = 10000 × (1 + 0.05 × 90/365)
    ///              = 10000 × 1.01233
    ///              = 10123.3 USDC
    ///
    /// @param principal    本金 (底层资产精度)
    /// @param couponRate   票面年化利率 (基点, 500 = 5%)
    /// @param maturityDays 到期天数
    /// @return payout      到期总支付 (本金 + 利息)
    function calculatePayout(
        uint256 principal,
        uint256 couponRate,
        uint256 maturityDays
    ) external pure returns (uint256 payout) {
        // 利息 = principal × couponRate/10000 × maturityDays/365
        uint256 interest = (principal * couponRate * maturityDays)
            / (BASIS_POINTS * DAYS_PER_YEAR);
        payout = principal + interest;
    }

    /// @notice 计算协议债券的折扣购买价格
    /// @dev    discountedPrice = marketPrice × (1 - discountRate/10000)
    ///
    /// 示例: REY 市场价 1.0 USDC, 折扣 10% (1000 bp)
    ///       discountedPrice = 1.0 × (1 - 0.1) = 0.9 USDC/REY
    ///
    /// @param marketPrice   REY 当前市场价格 (PRECISION 精度)
    /// @param discountRate  折扣率 (基点, 1000 = 10%)
    /// @return price        折扣后单价 (PRECISION 精度)
    function calculateDiscountPrice(
        uint256 marketPrice,
        uint256 discountRate
    ) external pure returns (uint256 price) {
        require(discountRate < BASIS_POINTS, "BondPricer: discount too high");
        price = (marketPrice * (BASIS_POINTS - discountRate)) / BASIS_POINTS;
    }

    /// @notice 计算当前应计利息 (用于债券二级市场定价)
    /// @dev    accruedInterest = principal × couponRate/10000 × elapsedDays/365
    ///
    /// @param principal     本金
    /// @param couponRate    票面年化利率 (基点)
    /// @param purchaseDate  购买时间戳
    /// @param currentTime   当前时间戳
    /// @return accrued      应计利息
    function calculateAccruedInterest(
        uint256 principal,
        uint256 couponRate,
        uint256 purchaseDate,
        uint256 currentTime
    ) external pure returns (uint256 accrued) {
        if (currentTime <= purchaseDate) return 0;
        uint256 elapsedDays = (currentTime - purchaseDate) / 1 days;
        accrued = (principal * couponRate * elapsedDays)
            / (BASIS_POINTS * DAYS_PER_YEAR);
    }

    /// @notice 计算债券公允价值 (本金 + 应计利息 - 剩余风险折扣)
    /// @dev    用于债券 NFT 二级市场的参考定价
    ///         fairValue = principal + accruedInterest
    ///         (简化版: 不考虑信用风险折扣; 生产环境应加入)
    ///
    /// @param principal     本金
    /// @param couponRate    票面年化利率 (基点)
    /// @param purchaseDate  购买时间戳
    /// @param maturityDate  到期时间戳
    /// @param currentTime   当前时间戳
    /// @return fairValue    公允价值
    function calculateFairValue(
        uint256 principal,
        uint256 couponRate,
        uint256 purchaseDate,
        uint256 maturityDate,
        uint256 currentTime
    ) external pure returns (uint256 fairValue) {
        if (currentTime >= maturityDate) {
            // 已到期: 公允价值 = 全额本息
            uint256 maturityDays = (maturityDate - purchaseDate) / 1 days;
            uint256 totalInterest = (principal * couponRate * maturityDays)
                / (BASIS_POINTS * DAYS_PER_YEAR);
            return principal + totalInterest;
        }

        // 未到期: 本金 + 已产生的利息
        uint256 elapsedDays = (currentTime - purchaseDate) / 1 days;
        uint256 accruedInterest = (principal * couponRate * elapsedDays)
            / (BASIS_POINTS * DAYS_PER_YEAR);

        fairValue = principal + accruedInterest;
    }
}
