// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

/// @title ReyToken - ReyFi 协议原生代币
/// @notice ERC-20 标准代币 + EIP-2612 Permit，总量 10 亿 REY
/// @dev 🔒 不可变合约 — 部署即终态，代币合约不可升级是用户信任的基石
///
/// 发行分配:
///   社区激励 & 流动性挖矿    40%   400,000,000 REY
///   核心团队 (4年线性归属)    18%   180,000,000 REY
///   生态基金                 15%   150,000,000 REY
///   协议债券储备              12%   120,000,000 REY
///   初始流动性引导             10%   100,000,000 REY
///   安全基金 & 审计            5%    50,000,000 REY
contract ReyToken is ERC20, ERC20Permit {
    // ============ 常量 ============

    /// @notice 总供应量: 1,000,000,000 REY (18 位精度)
    uint256 public constant TOTAL_SUPPLY = 1_000_000_000 * 1e18;

    // 分配比例（基点，总计 10000）
    uint256 public constant COMMUNITY_INCENTIVES = 4000;  // 40%
    uint256 public constant CORE_TEAM            = 1800;  // 18%
    uint256 public constant ECOSYSTEM_FUND       = 1500;  // 15%
    uint256 public constant BOND_RESERVE         = 1200;  // 12%
    uint256 public constant INITIAL_LIQUIDITY    = 1000;  // 10%
    uint256 public constant SECURITY_FUND        = 500;   // 5%

    // ============ 分配地址（部署时设定，不可更改）============

    address public immutable communityWallet;
    address public immutable teamWallet;
    address public immutable ecosystemWallet;
    address public immutable bondReserveWallet;
    address public immutable liquidityWallet;
    address public immutable securityWallet;

    // ============ 构造函数 ============

    /// @notice 部署 REY 代币，一次性按比例铸造到各钱包地址
    /// @param _communityWallet   社区激励 & 流动性挖矿钱包 (40%)
    /// @param _teamWallet        核心团队钱包 (18%)
    /// @param _ecosystemWallet   生态基金钱包 (15%)
    /// @param _bondReserveWallet 协议债券储备钱包 (12%)
    /// @param _liquidityWallet   初始流动性引导钱包 (10%)
    /// @param _securityWallet    安全基金 & 审计钱包 (5%)
    constructor(
        address _communityWallet,
        address _teamWallet,
        address _ecosystemWallet,
        address _bondReserveWallet,
        address _liquidityWallet,
        address _securityWallet
    ) ERC20("ReyFi Token", "REY") ERC20Permit("ReyFi Token") {
        require(_communityWallet != address(0), "ReyToken: invalid community wallet");
        require(_teamWallet != address(0), "ReyToken: invalid team wallet");
        require(_ecosystemWallet != address(0), "ReyToken: invalid ecosystem wallet");
        require(_bondReserveWallet != address(0), "ReyToken: invalid bond reserve wallet");
        require(_liquidityWallet != address(0), "ReyToken: invalid liquidity wallet");
        require(_securityWallet != address(0), "ReyToken: invalid security wallet");

        communityWallet = _communityWallet;
        teamWallet = _teamWallet;
        ecosystemWallet = _ecosystemWallet;
        bondReserveWallet = _bondReserveWallet;
        liquidityWallet = _liquidityWallet;
        securityWallet = _securityWallet;

        // 一次性铸造全部代币到对应钱包
        _mint(_communityWallet,   TOTAL_SUPPLY * COMMUNITY_INCENTIVES / 10000);
        _mint(_teamWallet,        TOTAL_SUPPLY * CORE_TEAM / 10000);
        _mint(_ecosystemWallet,   TOTAL_SUPPLY * ECOSYSTEM_FUND / 10000);
        _mint(_bondReserveWallet, TOTAL_SUPPLY * BOND_RESERVE / 10000);
        _mint(_liquidityWallet,   TOTAL_SUPPLY * INITIAL_LIQUIDITY / 10000);
        _mint(_securityWallet,    TOTAL_SUPPLY * SECURITY_FUND / 10000);
    }
}
