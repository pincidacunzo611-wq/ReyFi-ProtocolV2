# PerpetualMarket.sol 
面向文件：`src/futures/PerpetualMarket.sol`

---
## 重点
> 看下合约代码，然后业务上面需要了解：
1. 什么是 多头，空头？
2. 用btc举例：合约价格是什么？市场价格是什么？资金费率怎么算
3. 保证金和仓位是什么？

## 错误

### 1. 开仓手续费未实际收取

**问题**：`openPosition` 中计算了 `tradingFee`，但未从用户扣除、未转给 `feeCollector`，也未减少头寸记账 `margin`。注释写「从保证金中扣除」与代码不一致。

**建议**：

- 明确一种规则并写进代码：例如从 `marginAmount` 中扣费后再入账 `pos.margin`，或要求用户 `transferFrom(marginAmount + tradingFee)`，并 `safeTransfer(feeCollector, tradingFee)`。
- 保证 `pos.margin` 与合约实际为该头寸「锁定」的保证金一致，避免后续清算/平仓账务错误。

### 2. 杠杆与头寸规模未绑定

**问题**：仅校验 `leverage / PRECISION` 不超过 veREY 档位与市场上限，未校验 `margin`、`size`、`entryPrice`（名义价值）之间应满足的杠杆关系。可能出现保证金与名义不匹配，风控失效。

**建议**：

- 定义 `size` 与 `PRECISION` 的语义（基础币数量 / 名义 USDC / 1e18 缩放名义等），在文档与接口中固定。
- 开仓时增加不变式校验，例如：`notional = size * entryPrice / PRECISION`，要求 `notional <= margin * leverageMultiplier`（或协议选用的等价公式），不满足则 `revert`。

### 3. 清算条件未包含资金费（与平仓路径不一致）

**问题**：`_isLiquidatable` 使用 `effectiveMargin = margin + 未实现价差盈亏`，未扣累计资金费；`closePosition` / `liquidate` 会扣 `_calculateFundingCost`。链上「是否可清算」与真实结清结果可能不一致。

**建议**：

- 在清算判断中引入与平仓一致的有效权益：例如 `effectiveMargin = margin + pnl - fundingCost`（`fundingCost` 需与 `calculatePositionFunding` 一致，注意 `view` 中能否只读当前 `accFundingPerSize`）。
- `isLiquidatable`、前端展示、清算机器人应共用同一套辅助函数，避免分叉逻辑。
