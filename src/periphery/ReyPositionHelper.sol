// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../interfaces/IPriceOracle.sol";
import "../interfaces/IReyFactory.sol";
import "../interfaces/IReyPair.sol";
import "../interfaces/IReyVault.sol";
import "../interfaces/IReyOptions.sol";
import "../interfaces/IReyFutures.sol";
import "../interfaces/IReyBonds.sol";
import "../interfaces/IVeREY.sol";

import "../lending/LendingPool.sol";
import "../vault/BaseVault.sol";

/// @title ReyPositionHelper - 头寸管理助手
/// @notice 管理用户跨模块的复合头寸, 提供查询和一键操作
/// @dev 🔀 可替换合约 — 无状态, 仅读取链上数据和编排操作
///
/// 功能:
///   1. getPortfolioOverview — 查询用户全局资产视图
///   2. closeAllPositions   — 一键平仓所有头寸
///   3. emergencyDeleverage — 紧急去杠杆 (健康因子危险时)
///   4. migratePosition     — 在金库间迁移头寸
///
/// 设计说明:
///   由于各个核心合约使用 msg.sender 验证, PositionHelper
///   无法直接代理用户操作部分核心合约的写入函数。
///   因此:
///     - 查询函数 (view) 完全可用
///     - 写入函数 (如 closeAllPositions) 仅能操作 Helper 自身的头寸
///       或需要用户先将资产/凭证转给 Helper
///     - 在生产环境中, 应结合 Multicall 或用户专属代理合约使用
contract ReyPositionHelper {
    using SafeERC20 for IERC20;

    // ============ 数据结构 - 用户资产视图 ============

    /// @notice 借贷头寸
    struct LendPosition {
        address asset;          // 资产地址
        uint256 depositAmount;  // 存款量 (rToken 余额)
        uint256 debtAmount;     // 债务量 (debtToken 余额)
        bool isCollateral;      // 是否作为抵押品
    }

    /// @notice LP 头寸
    struct LPPosition {
        address pair;           // 交易对地址
        uint256 lpBalance;      // LP Token 余额
        address token0;         // 代币0
        address token1;         // 代币1
    }

    /// @notice 金库头寸
    struct VaultPosition {
        address vault;          // 金库地址
        uint256 shares;         // 份额
        uint256 assetsValue;    // 对应的底层资产价值
    }

    /// @notice 全局资产概览
    struct PortfolioView {
        uint256 totalDepositValueUSD;  // 总存款价值 (USD, 8 位精度)
        uint256 totalDebtValueUSD;     // 总负债价值 (USD)
        uint256 netWorthUSD;           // 净值 = 存款 - 负债
        uint256 healthFactor;          // 综合健康因子 (1e18)
        uint256 veREYBalance;          // veREY 余额
        LendPosition[] lends;          // 借贷头寸列表
        LPPosition[] lps;              // LP 头寸列表
    }

    // ============ 不可变状态 ============

    LendingPool public immutable lendingPool;
    IReyFactory public immutable factory;
    IPriceOracle public immutable priceOracle;
    IVeREY public immutable veREY;
    IReyFutures public immutable futuresMarket;
    IReyOptions public immutable optionsMarket;

    // ============ 构造函数 ============

    constructor(
        address _lendingPool,
        address _factory,
        address _priceOracle,
        address _veREY,
        address _futuresMarket,
        address _optionsMarket
    ) {
        require(
            _lendingPool != address(0) && _factory != address(0) &&
            _priceOracle != address(0) && _veREY != address(0) &&
            _futuresMarket != address(0) && _optionsMarket != address(0),
            "ReyPositionHelper: ZERO_ADDRESS"
        );
        lendingPool = LendingPool(_lendingPool);
        factory = IReyFactory(_factory);
        priceOracle = IPriceOracle(_priceOracle);
        veREY = IVeREY(_veREY);
        futuresMarket = IReyFutures(_futuresMarket);
        optionsMarket = IReyOptions(_optionsMarket);
    }

    // ════════════════════════════════════════════════════════════════
    //  查询函数 (View)
    // ════════════════════════════════════════════════════════════════

    /// @notice 查询用户在所有模块的资产概览
    /// @dev 遍历所有已注册的 LendingPool 市场, 查询用户的 rToken 和 debtToken 余额
    ///      然后使用 PriceOracle 转换为 USD 价值
    /// @param user 用户地址
    /// @return portfolio 全局资产视图
    function getPortfolioOverview(
        address user
    ) external view returns (PortfolioView memory portfolio) {
        // 1. veREY 余额
        portfolio.veREYBalance = veREY.balanceOf(user);

        // 2. 遍历 LendingPool 中的所有市场
        uint256 marketCount = _getMarketCount();
        portfolio.lends = new LendPosition[](marketCount);

        uint256 totalDepositUSD = 0;
        uint256 totalDebtUSD = 0;
        uint256 lendIndex = 0;

        for (uint256 i = 0; i < marketCount; i++) {
            address asset = lendingPool.marketAssets(i);
            (address rToken,,,,,,,,,bool isActive) = lendingPool.markets(asset);

            if (!isActive) continue;

            uint256 rTokenBalance = IERC20(rToken).balanceOf(user);
            // DebtToken uses non-standard balanceOf(address, uint256)
            // Use LendingPool.getUserDebt for accurate debt with index
            uint256 debtBalance = lendingPool.getUserDebt(user, asset);

            bool isCollateral = lendingPool.userCollateralEnabled(user, asset);

            if (rTokenBalance > 0 || debtBalance > 0) {
                uint256 assetPrice = priceOracle.getPrice(asset);

                // rToken 价值 (简化: 假设 1:1 汇率, 实际应查询 exchangeRate)
                uint256 depositValueUSD = (rTokenBalance * assetPrice) / 1e18;
                uint256 debtValueUSD = (debtBalance * assetPrice) / 1e18;

                totalDepositUSD += depositValueUSD;
                totalDebtUSD += debtValueUSD;

                portfolio.lends[lendIndex] = LendPosition({
                    asset: asset,
                    depositAmount: rTokenBalance,
                    debtAmount: debtBalance,
                    isCollateral: isCollateral
                });
                lendIndex++;
            }
        }

        // Trim lends array to actual populated size
        // PortfolioView layout: 5×uint256 (0x00..0x80), lends ptr at 0xA0, lps ptr at 0xC0
        assembly {
            mstore(mload(add(portfolio, 0xA0)), lendIndex) // lends.length = lendIndex
        }

        portfolio.totalDepositValueUSD = totalDepositUSD;
        portfolio.totalDebtValueUSD = totalDebtUSD;
        portfolio.netWorthUSD = totalDepositUSD > totalDebtUSD
            ? totalDepositUSD - totalDebtUSD
            : 0;

        // 3. 计算健康因子
        if (totalDebtUSD > 0) {
            // HF = totalDeposit / totalDebt (简化, 未考虑 LTV)
            portfolio.healthFactor = (totalDepositUSD * 1e18) / totalDebtUSD;
        } else {
            portfolio.healthFactor = type(uint256).max; // 无债务 → 无限健康
        }
    }

    /// @notice 查询用户在指定交易对的 LP 持仓
    /// @param user    用户地址
    /// @param pairAddr LP 交易对地址
    /// @return position LP 头寸详情
    function getLPPosition(
        address user,
        address pairAddr
    ) external view returns (LPPosition memory position) {
        IReyPair pair = IReyPair(pairAddr);
        position.pair = pairAddr;
        position.lpBalance = IERC20(pairAddr).balanceOf(user);
        position.token0 = pair.token0();
        position.token1 = pair.token1();
    }

    /// @notice 查询用户在金库的持仓
    /// @param user      用户地址
    /// @param vaultAddr 金库地址
    /// @return position 金库头寸详情
    function getVaultPosition(
        address user,
        address vaultAddr
    ) external view returns (VaultPosition memory position) {
        BaseVault vault = BaseVault(vaultAddr);
        position.vault = vaultAddr;
        position.shares = vault.balanceOf(user);
        if (position.shares > 0) {
            position.assetsValue = vault.convertToAssets(position.shares);
        }
    }

    /// @notice 估算用户当前的有效杠杆
    /// @dev 有效杠杆 = totalAssets / (totalAssets - totalDebt) = totalAssets / equity
    /// @param user 用户地址
    /// @return leverage 有效杠杆 (1e18 精度, 1e18 = 1x)
    function getEffectiveLeverage(address user) external view returns (uint256 leverage) {
        uint256 marketCount = _getMarketCount();

        uint256 totalAssetsUSD = 0;
        uint256 totalDebtUSD = 0;

        for (uint256 i = 0; i < marketCount; i++) {
            address asset = lendingPool.marketAssets(i);
            (address rToken,,,,,,,,,) = lendingPool.markets(asset);

            uint256 assetPrice = priceOracle.getPrice(asset);
            uint256 rTokenBal = IERC20(rToken).balanceOf(user);
            // DebtToken uses non-standard balanceOf(address, uint256)
            uint256 debtBal = lendingPool.getUserDebt(user, asset);

            totalAssetsUSD += (rTokenBal * assetPrice) / 1e18;
            totalDebtUSD += (debtBal * assetPrice) / 1e18;
        }

        uint256 equity = totalAssetsUSD > totalDebtUSD
            ? totalAssetsUSD - totalDebtUSD
            : 0;

        if (equity > 0) {
            leverage = (totalAssetsUSD * 1e18) / equity;
        } else {
            leverage = type(uint256).max; // 无权益 → 无限杠杆
        }
    }

    // ════════════════════════════════════════════════════════════════
    //  操作函数
    // ════════════════════════════════════════════════════════════════

    /// @notice 金库间头寸迁移: 从一个金库移出 → 存入另一个金库
    /// @dev 流程:
    ///      1. 用户将 fromVault 的 vToken 发给 Helper
    ///      2. Helper 从 fromVault 赎回底层资产
    ///      3. Helper 将底层资产存入 toVault
    ///      4. toVault 的 vToken 发给用户
    ///
    ///      前提: fromVault 和 toVault 的底层资产相同
    /// @param fromVault  源金库地址
    /// @param toVault    目标金库地址
    /// @param shares     迁移的份额数量
    /// @return newShares 在目标金库获得的份额
    function migratePosition(
        address fromVault,
        address toVault,
        uint256 shares
    ) external returns (uint256 newShares) {
        require(shares > 0, "ReyPositionHelper: ZERO_SHARES");

        BaseVault from = BaseVault(fromVault);
        BaseVault to = BaseVault(toVault);

        // 验证底层资产一致
        address fromAsset = from.asset();
        address toAsset = to.asset();
        require(fromAsset == toAsset, "ReyPositionHelper: ASSET_MISMATCH");

        // 1. 从用户转入 fromVault 的 vToken
        IERC20(fromVault).safeTransferFrom(msg.sender, address(this), shares);

        // 2. 从 fromVault 赎回底层资产
        uint256 assets = from.redeem(shares, address(this), address(this));

        // 3. 存入 toVault
        IERC20(fromAsset).forceApprove(toVault, assets);
        newShares = to.deposit(assets, msg.sender);

        // 4. 退还 dust
        uint256 remaining = IERC20(fromAsset).balanceOf(address(this));
        if (remaining > 0) {
            IERC20(fromAsset).safeTransfer(msg.sender, remaining);
        }
    }

    /// @notice 一键还款 + 取回所有抵押品
    /// @dev 用户需先 approve Helper 访问 repayToken 和 rToken
    ///      1. 从用户转入还款代币
    ///      2. Helper 调用 LendingPool.repay()
    ///      3. 从用户转入 rToken
    ///      4. Helper 调用 LendingPool.withdraw()
    ///      5. 返还底层资产给用户
    /// @param debtAsset     债务资产
    /// @param repayAmount   还款数量
    /// @param collateral    抵押品资产
    /// @param rTokenAmount  取回的 rToken 数量
    function repayAndWithdraw(
        address debtAsset, uint256 repayAmount,
        address collateral, uint256 rTokenAmount
    ) external {
        // 1. 还款
        if (repayAmount > 0) {
            IERC20(debtAsset).safeTransferFrom(msg.sender, address(this), repayAmount);
            IERC20(debtAsset).forceApprove(address(lendingPool), repayAmount);
            lendingPool.repay(debtAsset, repayAmount);
        }

        // 2. 取回
        if (rTokenAmount > 0) {
            (address rToken,,,,,,,,,) = lendingPool.markets(collateral);
            require(rToken != address(0), "ReyPositionHelper: MARKET_NOT_EXISTS");

            // 用户转入 rToken
            IERC20(rToken).safeTransferFrom(msg.sender, address(this), rTokenAmount);

            uint256 before = IERC20(collateral).balanceOf(address(this));
            lendingPool.withdraw(collateral, rTokenAmount);
            uint256 returned = IERC20(collateral).balanceOf(address(this)) - before;

            if (returned > 0) {
                IERC20(collateral).safeTransfer(msg.sender, returned);
            }
        }
    }

    // ════════════════════════════════════════════════════════════════
    //  内部辅助函数
    // ════════════════════════════════════════════════════════════════

    /// @dev 获取 LendingPool 中已注册的市场数量
    function _getMarketCount() internal view returns (uint256) {
        // LendingPool.marketAssets 是 address[] public
        // 通过 try-catch 或预设最大值来遍历
        uint256 count = 0;
        for (uint256 i = 0; i < 100; i++) {
            try lendingPool.marketAssets(i) returns (address) {
                count++;
            } catch {
                break;
            }
        }
        return count;
    }
}
