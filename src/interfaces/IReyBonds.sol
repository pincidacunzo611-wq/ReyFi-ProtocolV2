// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IReyBonds - 协议债券系统接口
/// @notice 管理债券发行、购买、赎回，以及协议自有流动性 (POL)
/// @dev 债券以 ERC-721 NFT 形式发行，共四种类型
interface IReyBonds {

    // ============ 枚举 ============

    /// @notice 债券等级
    /// @param Stable     稳定债券 (1-3月, 3-5% APY)
    /// @param Growth     增长债券 (3-12月, 5-12% APY)
    /// @param Protocol   协议债券 (6-24月, 以折扣价购买 REY)
    /// @param LP         LP 债券 (1-6月, 8-15% APY, LP 手续费打包)
    enum BondTier { Stable, Growth, Protocol, LP }

    // ============ 结构体 ============

    /// @notice 债券系列模板（由 DAO 治理创建）
    /// @param underlying    底层/支付资产
    /// @param tier          债券等级
    /// @param couponRate    票面年化利率 (基点, 如 500 = 5%)
    /// @param maturityDays  到期天数
    /// @param maxSupply     最大发行量 (底层资产计)
    /// @param totalIssued   已发行总量
    /// @param isActive      是否还在发行期
    struct BondSeries {
        address underlying;
        BondTier tier;
        uint256 couponRate;
        uint256 maturityDays;
        uint256 maxSupply;
        uint256 totalIssued;
        bool isActive;
    }

    /// @notice 单个债券 NFT 数据
    /// @param seriesId      所属系列 ID
    /// @param principal     本金 (底层资产数量)
    /// @param couponRate    票面利率 (基点)
    /// @param purchaseDate  购买时间戳
    /// @param maturityDate  到期时间戳
    /// @param tier          等级
    /// @param isRedeemed    是否已赎回
    struct BondData {
        uint256 seriesId;
        uint256 principal;
        uint256 couponRate;
        uint256 purchaseDate;
        uint256 maturityDate;
        BondTier tier;
        bool isRedeemed;
    }

    // ============ 债券工厂操作 ============

    /// @notice 创建新的债券系列
    function createSeries(
        address underlying,
        BondTier tier,
        uint256 couponRate,
        uint256 maturityDays,
        uint256 maxSupply
    ) external returns (uint256 seriesId);

    /// @notice 购买债券，铸造债券 NFT
    /// @param seriesId  系列 ID
    /// @param amount    本金数量 (底层资产)
    /// @return bondId   债券 NFT tokenId
    function purchaseBond(uint256 seriesId, uint256 amount) external returns (uint256 bondId);

    /// @notice 赎回到期债券 (本金 + 利息)
    /// @param bondId 债券 NFT tokenId
    /// @return payout 实际支付金额 (本金 + 利息)
    function redeemBond(uint256 bondId) external returns (uint256 payout);

    // ============ 查询操作 ============

    /// @notice 查询债券系列信息
    function getSeries(uint256 seriesId) external view returns (BondSeries memory);

    /// @notice 查询单个债券数据
    function getBondData(uint256 bondId) external view returns (BondData memory);

    /// @notice 计算债券到期收益
    /// @param bondId 债券 NFT tokenId
    /// @return payout 到期总支付 (本金 + 利息)
    function calculatePayout(uint256 bondId) external view returns (uint256 payout);

    /// @notice 查询债券是否已到期
    function isMatured(uint256 bondId) external view returns (bool);
}
