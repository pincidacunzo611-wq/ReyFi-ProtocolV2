// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/token/ERC721/extensions/ERC721Enumerable.sol";

/// @title BondNFT - 债券 NFT (ERC-721)
/// @notice 每张债券以 NFT 形式铸造，包含完整的债券数据
/// @dev 🔒 不可变合约 — 债券数据上链后不可变，保证持有者权益
///
/// 设计要点:
///   - 每个 tokenId 对应一张债券
///   - 债券数据仅由授权的 BondFactory 写入
///   - 债券 NFT 可在二级市场自由交易
///   - 到期债券可作为 ReyLend 抵押物
///   - 使用 ERC721Enumerable 方便遍历用户持有的所有债券
contract BondNFT is ERC721, ERC721Enumerable {

    // ============ 类型定义 ============

    /// @notice 债券等级
    enum BondTier { Stable, Growth, Protocol, LP }

    /// @notice 单张债券数据 (链上永久存储)
    struct BondData {
        uint256 seriesId;        // 所属系列 ID
        uint256 principal;       // 本金 (底层资产单位)
        uint256 couponRate;      // 票面年化利率 (基点, 500 = 5%)
        uint256 purchaseDate;    // 购买时间戳
        uint256 maturityDate;    // 到期时间戳
        BondTier tier;           // 等级
        address underlying;      // 底层/支付资产地址
        bool isRedeemed;         // 是否已赎回
    }

    // ============ 状态变量 ============

    /// @notice 授权的铸造者 (BondFactory 合约)
    address public immutable bondFactory;

    /// @notice 自增 tokenId 计数器
    uint256 private _nextTokenId;

    /// @notice tokenId → 债券数据
    mapping(uint256 => BondData) private _bondData;

    // ============ 事件 ============

    event BondMinted(
        uint256 indexed tokenId,
        address indexed buyer,
        uint256 indexed seriesId,
        uint256 principal,
        uint256 maturityDate
    );
    event BondRedeemed(uint256 indexed tokenId, address indexed holder, uint256 payout);

    // ============ 修饰符 ============

    modifier onlyFactory() {
        require(msg.sender == bondFactory, "BondNFT: caller is not BondFactory");
        _;
    }

    // ============ 构造函数 ============

    /// @param _bondFactory 授权铸造地址 (BondFactory 合约)
    constructor(address _bondFactory) ERC721("ReyFi Bond", "rBOND") {
        require(_bondFactory != address(0), "BondNFT: invalid factory address");
        bondFactory = _bondFactory;
    }

    // ============ 铸造 (仅 BondFactory) ============

    /// @notice 铸造新的债券 NFT
    /// @param to         买家地址
    /// @param seriesId   系列 ID
    /// @param principal  本金
    /// @param couponRate 票面利率 (基点)
    /// @param maturityDate 到期时间戳
    /// @param tier       等级
    /// @param underlying 底层资产地址
    /// @return tokenId   新铸造的 NFT tokenId
    function mint(
        address to,
        uint256 seriesId,
        uint256 principal,
        uint256 couponRate,
        uint256 maturityDate,
        BondTier tier,
        address underlying
    ) external onlyFactory returns (uint256 tokenId) {
        tokenId = _nextTokenId++;

        _bondData[tokenId] = BondData({
            seriesId: seriesId,
            principal: principal,
            couponRate: couponRate,
            purchaseDate: block.timestamp,
            maturityDate: maturityDate,
            tier: tier,
            underlying: underlying,
            isRedeemed: false
        });

        _safeMint(to, tokenId);

        emit BondMinted(tokenId, to, seriesId, principal, maturityDate);
    }

    /// @notice 标记债券已赎回 (仅 BondFactory)
    /// @param tokenId 债券 ID
    /// @param payout  赎回总额
    function markRedeemed(uint256 tokenId, uint256 payout) external onlyFactory {
        require(_ownerOf(tokenId) != address(0), "BondNFT: bond does not exist");
        require(!_bondData[tokenId].isRedeemed, "BondNFT: already redeemed");

        _bondData[tokenId].isRedeemed = true;
        emit BondRedeemed(tokenId, ownerOf(tokenId), payout);
    }

    // ============ 查询操作 ============

    /// @notice 获取债券完整数据
    function getBondData(uint256 tokenId) external view returns (BondData memory) {
        require(_ownerOf(tokenId) != address(0), "BondNFT: bond does not exist");
        return _bondData[tokenId];
    }

    /// @notice 查询债券是否已到期
    function isMatured(uint256 tokenId) external view returns (bool) {
        require(_ownerOf(tokenId) != address(0), "BondNFT: bond does not exist");
        return block.timestamp >= _bondData[tokenId].maturityDate;
    }

    /// @notice 查询债券是否已赎回
    function isRedeemed(uint256 tokenId) external view returns (bool) {
        require(_ownerOf(tokenId) != address(0), "BondNFT: bond does not exist");
        return _bondData[tokenId].isRedeemed;
    }

    /// @notice 获取当前 tokenId 计数
    function nextTokenId() external view returns (uint256) {
        return _nextTokenId;
    }

    /// @notice 获取用户持有的所有债券 ID 列表
    /// @param owner 用户地址
    /// @return bondIds 债券 ID 数组
    function getBondsByOwner(address owner) external view returns (uint256[] memory bondIds) {
        uint256 balance = balanceOf(owner);
        bondIds = new uint256[](balance);
        for (uint256 i = 0; i < balance; i++) {
            bondIds[i] = tokenOfOwnerByIndex(owner, i);
        }
    }

    // ============ 必需的覆盖 (ERC721 + ERC721Enumerable) ============

    function _update(address to, uint256 tokenId, address auth)
        internal
        override(ERC721, ERC721Enumerable)
        returns (address)
    {
        return super._update(to, tokenId, auth);
    }

    function _increaseBalance(address account, uint128 value)
        internal
        override(ERC721, ERC721Enumerable)
    {
        super._increaseBalance(account, value);
    }

    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(ERC721, ERC721Enumerable)
        returns (bool)
    {
        return super.supportsInterface(interfaceId);
    }
}
