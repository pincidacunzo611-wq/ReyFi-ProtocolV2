# ReyFi Protocol V2

> **一体化 DeFi 协议 —— 让流动性自我增殖的金融操作系统**

```
UniswapV2 · Aave · Vault · Leverage · Options · Futures · Bonds · DAO
          ↕           ↕         ↕          ↕         ↕        ↕
      ┌──────────────────────────────────────────────────────────┐
      │          统一流动性层 (Unified Liquidity Layer)            │
      │            REY Token · veREY 治理权重                     │
      └──────────────────────────────────────────────────────────┘
```

---

## 目录

- [1. 设计哲学](#1-设计哲学)
- [2. 协议全景架构](#2-协议全景架构)
- [3. 核心代币经济](#3-核心代币经济)
- [4. 八大模块详解](#4-八大模块详解)
  - [4.1 ReySwap — AMM DEX](#41-reyswap--amm-dex)
  - [4.2 ReyLend — 借贷市场](#42-reylend--借贷市场)
  - [4.3 ReyVault — 智能金库](#43-reyvault--智能金库)
  - [4.4 ReyLeverage — 杠杆引擎](#44-reyleverage--杠杆引擎)
  - [4.5 ReyOptions — 期权市场](#45-reyoptions--期权市场)
  - [4.6 ReyFutures — 永续期货](#46-reyfutures--永续期货)
  - [4.7 ReyBonds — 协议债券](#47-reybonds--协议债券)
  - [4.8 ReyDAO — 治理系统](#48-reydao--治理系统)
- [5. 统一入口层 — 简化用户操作](#5-统一入口层--简化用户操作)
- [6. 模块联动关系图](#6-模块联动关系图)
- [7. 用户旅程示例](#7-用户旅程示例)
- [8. 风控体系](#8-风控体系)
- [9. 合约架构](#9-合约架构)
- [10. 开发与部署](#10-开发与部署)

---

## 1. 设计哲学

### 🎯 核心问题

传统 DeFi 生态中，DEX、借贷、金库、衍生品各自为战：

| 痛点 | 传统 DeFi | ReyFi 解法 |
|------|-----------|------------|
| 流动性碎片化 | 每个协议锁定独立 TVL | **统一流动性层**：一份资产同时为 DEX/借贷/衍生品提供流动性 |
| 用户迁移成本低 | 用户随时跳到收益更高的协议 | **复合头寸粘度**：用户在多个模块建立头寸后, 退出成本指数级上升 |
| 资本效率低下 | LP Token 闲置在钱包 | **流动性嵌套**：LP→抵押物→金库策略→衍生品保证金, 层层复用 |
| 治理形同虚设 | 投票 ≠ 利益绑定 | **veREY 深度绑定**：治理权重直接影响借贷利率、挖矿加速、清算优先权 |

### 🧬 设计原则

1. **流动性复用 (Liquidity Composability)** — 一份底层资产可在多个模块中同时产生收益
2. **头寸互锁 (Position Interlocking)** — 模块之间存在有意义的依赖关系，而非简单聚合
3. **风险传导可控 (Controlled Risk Propagation)** — 模块联动但有熔断隔离机制
4. **治理即特权 (Governance = Privilege)** — veREY 持有量直接解锁协议内特权功能

---

## 2. 协议全景架构

```
┌─────────────────────────────────────────────────────────────────────┐
│                        用户界面层 (Frontend)                         │
├─────────────────────────────────────────────────────────────────────┤
│                                                                     │
│  ┌──────────┐ ┌──────────┐ ┌──────────┐ ┌──────────┐              │
│  │ ReySwap  │ │ ReyLend  │ │ ReyVault │ │   ReyDAO │              │
│  │  (DEX)   │ │ (借贷)   │ │  (金库)  │ │  (治理)  │              │
│  └────┬─────┘ └────┬─────┘ └────┬─────┘ └────┬─────┘              │
│       │             │            │             │                    │
│  ┌────┴─────┐ ┌────┴─────┐ ┌───┴──────┐                           │
│  │ReyLever  │ │ReyOption │ │ReyFuture │                            │
│  │ (杠杆)   │ │ (期权)   │ │ (期货)   │                            │
│  └────┬─────┘ └────┬─────┘ └────┬─────┘                            │
│       │             │            │                                  │
│  ┌────┴─────────────┴────────────┴──────┐                           │
│  │          ReyBonds (协议债券)           │                           │
│  └──────────────────┬───────────────────┘                           │
│                     │                                               │
├─────────────────────┼───────────────────────────────────────────────┤
│  ┌──────────────────┴───────────────────┐                           │
│  │    统一流动性层 (Unified Liquidity)    │                           │
│  │  ┌─────────┐ ┌──────────┐ ┌────────┐ │                          │
│  │  │ 预言机  │ │ 清算引擎 │ │ 风控   │ │                           │
│  │  └─────────┘ └──────────┘ └────────┘ │                           │
│  └──────────────────────────────────────┘                           │
│                                                                     │
├─────────────────────────────────────────────────────────────────────┤
│                REY Token / veREY / rToken 代币层                     │
└─────────────────────────────────────────────────────────────────────┘
```

---

## 3. 核心代币经济

### 3.1 REY — 协议原生代币

| 属性 | 描述 |
|------|------|
| 类型 | ERC-20 |
| 总量 | 1,000,000,000 REY |
| 用途 | 治理投票、质押、交易手续费折扣、保险基金、协议分红 |

**发行分配:**

```
社区激励 & 流动性挖矿    40%   ████████████████████
核心团队 (4年线性归属)    18%   █████████
生态基金                 15%   ███████▌
协议债券储备              12%   ██████
初始流动性引导             10%   █████
安全基金 & 审计            5%    ██▌
```

### 3.2 veREY — 投票托管代币

用户将 REY 锁定 1 周 ~ 4 年获得 veREY，**锁定时间越长，权重越大**：

```
veREY 数量 = REY数量 × (锁定剩余天数 / 4年天数)
```

**veREY 特权 (这是用户粘度的核心):**

| 特权 | 效果 | 联动模块 |
|------|------|---------|
| 🎯 借贷利率折扣 | veREY 越多，借款利率最高降低 50% | ReyLend |
| ⚡ 挖矿加速 | 最高 2.5x 流动性挖矿奖励加速 | ReySwap, ReyVault |
| 🛡️ 清算保护 | 清算前有 1-6 小时的宽限期 | ReyLend, ReyLeverage |
| 📊 期权折扣 | 购买期权保费降低 10-30% | ReyOptions |
| 🗳️ 治理投票 | 决定资金池参数、利率模型、新资产上线 | ReyDAO |
| 💰 协议分红 | 按 veREY 比例分享协议收入的 50% | 全局 |
| 🔓 高级策略 | 解锁金库中的杠杆策略和套利策略 | ReyVault |

### 3.3 rToken — 生息代币

存入任何资产到 ReyLend 后获得 `rToken` (如 rETH, rUSDC)。rToken 是**一等公民**，可以：

- ✅ 作为 ReySwap 的流动性
- ✅ 作为 ReyFutures 的保证金
- ✅ 存入 ReyVault 自动复利
- ✅ 作为 ReyBonds 的底层资产

---

## 4. 八大模块详解

### 4.1 ReySwap — AMM DEX

> **核心**: UniswapV2 恒定乘积做市商 + 协议深度集成

#### 基础机制

- 恒定乘积公式: `x * y = k`
- 0.3% 交易手续费 (其中 0.25% → LP, 0.05% → 协议金库)
- 支持任意 ERC-20 交易对创建

#### 🔗 联动设计

| 输入 | 联动方向 | 输出 |
|------|---------|------|
| LP Token | → ReyLend | 可作为借贷抵押物 (LTV 60-75%) |
| LP Token | → ReyVault | 存入金库自动复利交易手续费 |
| LP Token | → ReyLeverage | 杠杆做多/做空 LP 头寸 |
| LP Token | → ReyFutures | 期货合约保证金 |
| 交易手续费 | → 协议金库 | 0.05% 进入 ReyDAO 管理的金库 |
| veREY 持有者 | → 挖矿加速 | LP挖矿奖励最高 2.5x 加速 |
| ReyOptions | → 价格发现 | 期权行权通过 ReySwap 路由执行 |

#### 特殊功能: 闪电兑换 (Flash Swap)

借助闪电兑换实现**单交易杠杆建仓**：

```solidity
// 伪代码: 一笔交易中完成 3x 杠杆 LP
1. FlashSwap 借出 2x 本金的 Token
2. 与自有 1x 本金组成 LP
3. LP Token 存入 ReyLend 作为抵押物
4. 从 ReyLend 借出 Token 偿还 FlashSwap
```

---

### 4.2 ReyLend — 借贷市场

> **核心**: Aave 式的超额抵押借贷 + 利率模型 + 协议联动

#### 基础机制

- 超额抵押借贷, 支持多资产抵押
- 动态利率模型 (基于资金利用率的分段利率)
- 清算阈值: 当健康因子 < 1 时触发清算

#### 利率模型

```
当 利用率 U ≤ 最优利用率 U_optimal:
    借款利率 = 基础利率 + (U / U_optimal) × Slope1

当 利用率 U > U_optimal:
    借款利率 = 基础利率 + Slope1 + ((U - U_optimal) / (1 - U_optimal)) × Slope2
```

**veREY 利率折扣公式:**

```
实际利率 = 基础利率 × (1 - min(veREY_balance / veREY_threshold, 0.5))
```

#### 🔗 联动设计

| 输入 | 联动方向 | 输出 |
|------|---------|------|
| rToken (存款凭证) | → ReySwap | rToken 可以交易, 提供流动性 |
| rToken | → ReyVault | 自动复利策略 |
| rToken | → ReyFutures | 可作为期货保证金 |
| ReySwap LP Token | → 抵押物 | 接受 LP Token 作为合格抵押物 |
| ReyBonds 到期债券 | → 抵押物 | 已到期的债券 NFT 可作为抵押物 |
| 清算拍卖 | → ReySwap | 清算资产通过 ReySwap 路由出售 |
| veREY | → 利率折扣 | 持有者享受最高 50% 借款利率折扣 |
| veREY | → 清算宽限 | 清算前自动获得 1-6 小时宽限期 |
| ReyOptions | → 清算保险 | 可购买看跌期权对冲清算风险 |

#### 特殊功能: 信用委托 (Credit Delegation)

veREY 持有者可以将自己的借贷额度委托给其他地址：

```
委托额度 = 自身可借额度 × min(veREY_balance / veREY_total, 0.3)
```

这鼓励 veREY 大户为协议注入更多信用流动性。

---

### 4.3 ReyVault — 智能金库

> **核心**: 策略化资产管理 + 风险分层 + 自动复利

#### 金库分层架构

```
┌──────────────────────────────────────────────┐
│            🏦 ReyVault 金库矩阵               │
├──────────────┬──────────────┬────────────────┤
│   稳健层     │   增长层      │    激进层      │
│  (Stable)    │  (Growth)    │  (Aggressive)  │
├──────────────┼──────────────┼────────────────┤
│ • 存款生息   │ • LP 自动复利 │ • 杠杆 LP     │
│ • 债券收益   │ • 借贷套利    │ • 期权卖方策略 │
│ • 国库管理   │ • 跨池套利    │ • Delta 对冲   │
├──────────────┼──────────────┼────────────────┤
│ APY: 3-8%    │ APY: 8-20%   │ APY: 20-100%+ │
│ 风险: ⭐     │ 风险: ⭐⭐⭐  │ 风险: ⭐⭐⭐⭐⭐│
│ 门槛: 无     │ 门槛: veREY  │ 门槛: 高veREY  │
└──────────────┴──────────────┴────────────────┘
```

#### 🔗 联动设计

| 输入 | 联动方向 | 输出 |
|------|---------|------|
| 闲置资产 | → ReyLend | 金库自动将闲置资产存入借贷池生息 |
| LP Token | → 自动复利 | 自动收割ReySwap手续费并再投资 |
| 策略收益 | → ReyBonds | 稳定收益流可打包为固定利率债券 |
| 金库份额 | → ReyLend | 金库份额 (vToken) 可作为抵押物 |
| ReyOptions | → 策略组件 | 激进层使用期权进行对冲和收益增强 |
| ReyFutures | → Delta对冲 | 使用期货对冲 LP 无常损失 |
| veREY | → 策略解锁 | 高 veREY 持有者解锁增长层/激进层策略 |
| ReyDAO | → 策略治理 | DAO 投票决定新策略上线、参数调整 |

#### 特殊功能: 策略组合器 (Strategy Composer)

用户可以自由组合多个策略原子, 构建个性化收益策略:

```
策略示例: "保守套利者"
├── 50% → ReyLend 存款 (rUSDC)
├── 30% → ReySwap ETH/USDC LP → 自动复利
└── 20% → ReyBonds 购买3月期债券

策略示例: "激进杠杆者" (需 veREY ≥ 10,000)
├── 存入 ETH → ReyLend 获得 rETH
├── rETH → ReySwap ETH/USDC LP
├── LP Token → ReyLend 抵押借出 USDC
├── USDC → 再次 LP → 循环 (实现 3x 杠杆)
└── 买入 ETH 看跌期权对冲
```

---

### 4.4 ReyLeverage — 杠杆引擎

> **核心**: 统一杠杆入口 + 多模块联动的杠杆工具

#### 杠杆类型

| 类型 | 最大杠杆 | 机制 | 清算条件 |
|------|---------|------|---------|
| 杠杆借贷 | 5x | 循环借贷 (借→存→借) | 健康因子 < 1 |
| 杠杆 LP | 3x | FlashSwap + LP 抵押 | LP 净值 < 清算线 |
| 杠杆期货 | 20x | 保证金交易 | 保证金率 < 维持保证金 |
| 杠杆期权 | N/A | 期权本身自带杠杆 | 期权到期 / 行权 |

#### 🔗 联动设计

| 输入 | 联动方向 | 输出 |
|------|---------|------|
| ReySwap FlashSwap | → 单交易建仓 | 一笔交易完成杠杆 LP |
| ReyLend | → 循环借贷 | 实现现货杠杆 |
| ReyFutures | → 保证金杠杆 | 期货合约杠杆 |
| ReyOptions | → 风险对冲 | 自动建议搭配对冲期权 |
| veREY | → 杠杆上限 | 更多 veREY → 更高杠杆倍数 |
| veREY | → 清算保护 | 杠杆头寸清算宽限期 |
| ReyVault | → 策略杠杆 | 金库策略的杠杆执行层 |

#### 杠杆等级机制

```
veREY 持有量       → 解锁杠杆倍数
0       veREY     → 最多 2x 杠杆
1,000   veREY     → 最多 5x 杠杆
10,000  veREY     → 最多 10x 杠杆
100,000 veREY     → 最多 20x 杠杆 + 清算保护 + 优先清算权
```

> 💡 **粘度设计**: 用户如果想使用更高杠杆, 就必须锁定更多 REY 为 veREY, 锁定期最长 4 年。这形成了强烈的迁移成本。

---

### 4.5 ReyOptions — 期权市场

> **核心**: 链上欧式期权 + AMM 定价 + 协议内对冲

#### 基础机制

- 支持看涨 (Call) 和看跌 (Put) 期权
- Black-Scholes 简化定价模型 (链上可计算)
- 到期自动结算, 盈利通过 ReySwap 路由兑换

#### 定价模型

```
期权费 = 内在价值 + 时间价值

内在价值_Call = max(0, 现价 - 行权价)
内在价值_Put  = max(0, 行权价 - 现价)

时间价值 ≈ σ × √T × S × 调整系数

其中:
  σ = 隐含波动率 (由期权池供需决定)
  T = 到期时间 (年化)
  S = 标的现价
  调整系数 = 基于veREY的折扣 (0.7 ~ 1.0)
```

#### 🔗 联动设计

| 输入 | 联动方向 | 输出 |
|------|---------|------|
| ReySwap | → 价格喂价 | TWAP 价格作为标的价格 |
| ReySwap | → 行权执行 | 到期行权通过 ReySwap 路由执行 |
| ReyLend 存款 | → 期权卖方保证金 | rToken 可作为期权卖方的保证金 |
| ReyLeverage | → 对冲工具 | 杠杆头寸可购买看跌期权自动对冲 |
| ReyVault | → 策略组件 | 金库激进策略使用期权增强收益 |
| ReyFutures | → 组合头寸 | 期权 + 期货构建结构化产品 |
| veREY | → 保费折扣 | veREY 持有者享受 10-30% 保费折扣 |
| ReyBonds | → 利率期权 | 可对协议利率变动进行对冲 |

#### 特殊功能: 保护性看跌 (Protective Put)

系统自动为 ReyLend 借款人推荐保护性看跌期权:

```
当用户建立 ETH 抵押借款仓位时:
  系统计算清算价格 P_liq
  自动推荐: 行权价 = P_liq × 1.1 的看跌期权
  如果用户购买, 健康因子计算给予 bonus
```

> 💡 **粘度设计**: 期权保护使借贷更安全, 鼓励用户同时使用借贷和期权模块。

---

### 4.6 ReyFutures — 永续期货

> **核心**: 永续合约 + 资金费率 + 协议内流动性

#### 基础机制

- 永续合约 (无到期日)
- 资金费率机制维持合约价格与现货价格锚定
- 最大杠杆 20x (受 veREY 等级限制)

#### 资金费率公式

```
资金费率 = clamp(
  (合约标记价格 - 现货指数价格) / 现货指数价格,
  -0.1%,
  +0.1%
) × 时间系数

每8小时结算一次:
  标记价格 > 现货价格: 多头支付空头
  标记价格 < 现货价格: 空头支付多头
```

#### 🔗 联动设计

| 输入 | 联动方向 | 输出 |
|------|---------|------|
| ReySwap TWAP | → 现货指数价格 | ReySwap 的价格作为指数价格 |
| rToken | → 保证金 | 借贷存款凭证可作为期货保证金 (生息保证金!) |
| LP Token | → 保证金 | LP Token 也可以作为保证金 |
| ReyVault | → Delta 对冲 | 金库使用期货对冲 LP 无常损失 |
| ReyOptions | → 组合产品 | 期权 + 期货 = 结构化产品 |
| ReyLeverage | → 杠杆执行 | 杠杆引擎的底层执行层之一 |
| veREY | → 杠杆上限 | 决定可用最大杠杆 |
| 清算罚金 | → 保险基金 | 清算罚金进入协议安全基金 |

#### 特殊功能: 生息保证金

```
传统期货: 保证金 = 闲置 USDC (0% 收益)
ReyFi期货: 保证金 = rUSDC (持续生息 3-8% APY)

用户的期货保证金同时在 ReyLend 中生息!
→ 即使期货交易持平, 用户依然获得借贷利息收入
```

> 💡 **粘度设计**: 用户为了获得生息保证金, 必须先在 ReyLend 存款, 形成双模块绑定。

---

### 4.7 ReyBonds — 协议债券

> **核心**: 固定利率债券 + 协议融资 + 收益确定性

#### 债券类型

| 类型 | 期限 | 利率 | 底层资产 |
|------|------|------|---------|
| 稳定债券 | 1-3 月 | 3-5% APY | 协议金库稳定资产 |
| 增长债券 | 3-12 月 | 5-12% APY | 金库策略收益流 |
| 协议债券 | 6-24 月 | 可变 | REY 代币折扣发行 |
| LP 债券 | 1-6 月 | 8-15% APY | LP 手续费收益打包 |

#### 债券 NFT

每个债券是一个 ERC-721 NFT, 包含:

```solidity
struct Bond {
    uint256 bondId;           // 唯一ID
    address underlying;       // 底层资产
    uint256 principal;        // 本金
    uint256 couponRate;       // 票面利率
    uint256 maturityDate;     // 到期日
    uint256 purchaseDate;     // 购买日
    BondTier tier;            // 债券等级
    bool isRedeemed;          // 是否已赎回
}
```

#### 🔗 联动设计

| 输入 | 联动方向 | 输出 |
|------|---------|------|
| ReyVault 收益 | → 债券底层资产 | 金库稳定收益打包为固定利率债券 |
| ReySwap LP 手续费 | → LP债券 | LP 手续费收益打包为债券 |
| 债券 NFT | → ReyLend | 到期债券可作为借贷抵押物 |
| 债券 NFT | → ReySwap | 债券 NFT 可在二级市场交易 |
| 协议债券 | → REY 购买 | 用户以折扣价用稳定币购买 REY |
| ReyDAO | → 债券参数 | DAO 决定债券利率、期限、发行量 |
| veREY | → 优先认购 | veREY 持有者优先认购热门债券 |
| ReyOptions | → 利率对冲 | 可购买利率期权对冲利率波动 |

#### 特殊功能: 协议自有流动性 (POL)

```
协议债券机制:
1. 用户用 USDC 以 10% 折扣购买 REY 债券
2. 债券锁定 6 个月
3. 协议获得的 USDC 用于:
   - 50% → 添加 REY/USDC LP (协议自有流动性)
   - 30% → 金库策略投资
   - 20% → 安全基金

结果: 协议不依赖外部流动性提供者, 自身掌控流动性
```

> 💡 **粘度设计**: 债券锁定期 + 折扣购买 REY 形成强烈的时间绑定。债券到期后, 用户倾向于将 REY 锁定为 veREY 获取更多特权, 形成循环。

---

### 4.8 ReyDAO — 治理系统

> **核心**: veREY 加权投票 + 量表投票 + 深度协议控制

#### 治理架构

```
┌─────────────────────────────────────────────┐
│              ReyDAO 治理层级                  │
├─────────────────────────────────────────────┤
│                                             │
│  第一层: 核心参数治理 (需 > 66% 投票)        │
│  ├── 利率模型参数调整                        │
│  ├── 清算阈值修改                           │
│  ├── 新资产上线/下线                         │
│  └── 协议费率设定                            │
│                                             │
│  第二层: 策略治理 (需 > 50% 投票)            │
│  ├── 金库新策略审批                          │
│  ├── 债券发行参数                            │
│  ├── 挖矿奖励分配 (量表投票)                 │
│  └── 期权/期货新交易对                       │
│                                             │
│  第三层: 紧急治理 (多签 + 时间锁)            │
│  ├── 协议暂停                               │
│  ├── 紧急参数调整                            │
│  └── 安全基金动用                            │
│                                             │
└─────────────────────────────────────────────┘
```

#### 量表投票 (Gauge Voting)

veREY 持有者每周投票决定各个流动性池的 REY 挖矿奖励分配:

```
每周 REY 排放总量: 1,000,000 REY

veREY 持有者投票分配:
  ETH/USDC 池:  35% → 350,000 REY/周
  REY/ETH 池:   25% → 250,000 REY/周
  WBTC/USDC 池: 20% → 200,000 REY/周
  稳定币池:      15% → 150,000 REY/周
  新资产池:       5% →  50,000 REY/周
```

#### 🔗 联动设计

| 输入 | 联动方向 | 输出 |
|------|---------|------|
| veREY | → 投票权重 | 锁定 REY → veREY → 治理权 |
| 量表投票 | → ReySwap | 决定各池挖矿奖励分配 |
| 参数投票 | → ReyLend | 修改利率模型、LTV、清算阈值 |
| 策略投票 | → ReyVault | 审批新金库策略 |
| 发行投票 | → ReyBonds | 决定债券发行参数 |
| 参数投票 | → ReyOptions | 调整期权定价参数、支持资产 |
| 参数投票 | → ReyFutures | 调整杠杆上限、资金费率参数 |
| 协议收入 | → veREY 分红 | 50% 协议收入按 veREY 比例分红 |
| 贿赂市场 | → 外部协议 | 外部项目可贿赂 veREY 投票者引导流动性 |

> 💡 **粘度设计**: 治理权力渗透到每个模块, 拥有 veREY 意味着在整个协议中拥有特权。退出 = 放弃所有特权。

---

## 5. 统一入口层 — 简化用户操作

### 🎯 设计问题

> 8个模块直接暴露给用户会导致操作极其复杂。一个"杠杆 LP + 期权对冲"需要用户手动调用 5+ 个合约、批准 8+ 次授权。
> 
> **解法**: 借鉴 Uniswap Router02 的设计理念，构建**统一外围合约层 (Periphery Layer)**，将复杂的多步跨模块操作封装为单笔交易。

### 5.1 架构分层: 核心层 vs 外围层

```
┌─────────────────────────────────────────────────────────────────┐
│                        用户 / 前端                              │
├─────────────────────────────────────────────────────────────────┤
│                                                                 │
│  ┌─────────────────── 外围层 (Periphery) ──────────────────┐    │
│  │                                                         │    │
│  │  🔀 ReyRouter         一站式路由, 所有操作的统一入口      │    │
│  │  🔀 ReyZap            一键组合操作 (存款→LP→金库→对冲)   │    │
│  │  🔀 ReyMulticall      批量调用, 多步操作原子化执行        │    │
│  │  🔀 ReyPositionHelper 头寸管理助手 (一键开仓/平仓/迁移)  │    │
│  │  🔄 ReyAccountManager 账户管理 (授权/限额/子账户)        │    │
│  │                                                         │    │
│  └────────────────────────┬────────────────────────────────┘    │
│                           │ 统一调用接口                         │
│  ┌────────────────────────▼────────────────────────────────┐    │
│  │                   核心层 (Core)                          │    │
│  │  ReySwap · ReyLend · ReyVault · ReyLeverage             │    │
│  │  ReyOptions · ReyFutures · ReyBonds · ReyDAO            │    │
│  └─────────────────────────────────────────────────────────┘    │
│                                                                 │
└─────────────────────────────────────────────────────────────────┘

设计原则:
• 核心层合约: 只关心单一职责的原子操作, 无状态无依赖
• 外围层合约: 编排跨模块操作, 面向用户体验优化
• 用户只需与外围层交互, 永远不需要直接调用核心层
```

### 5.2 ReyRouter — 一站式路由 (类比 Uniswap Router02)

> 所有用户操作的**唯一入口**。用户只需 `approve` ReyRouter 一次, 后续所有操作零额外授权。

#### 核心设计

```solidity
/// @title ReyRouter - 统一操作入口
/// @notice 类似 Uniswap Router02, 封装所有多步操作为单笔交易
/// @dev 无状态合约, 不持有任何用户资金, 可随时部署新版本替换
contract ReyRouter {

    // ============ 模块引用 ============
    IReySwap     public immutable reySwap;
    IReyLend     public immutable reyLend;
    IReyVault    public immutable reyVault;
    IReyLeverage public immutable reyLeverage;
    IReyOptions  public immutable reyOptions;
    IReyFutures  public immutable reyFutures;
    IReyBonds    public immutable reyBonds;
    IWETH        public immutable WETH;

    // ============ DEX 操作 (对标 UniswapV2 Router02) ============

    /// @notice 添加流动性 (支持原生 ETH)
    function addLiquidity(
        address tokenA, address tokenB,
        uint amountADesired, uint amountBDesired,
        uint amountAMin, uint amountBMin,
        address to, uint deadline
    ) external returns (uint amountA, uint amountB, uint liquidity);

    function addLiquidityETH(...) external payable returns (...);

    /// @notice 兑换 (支持精确输入/精确输出)
    function swapExactTokensForTokens(...) external returns (...);
    function swapTokensForExactTokens(...) external returns (...);
    function swapExactETHForTokens(...)   external payable returns (...);

    // ============ 借贷操作 ============

    /// @notice 一步完成: 存款 + 获得 rToken
    function deposit(address asset, uint amount) external;

    /// @notice 一步完成: 存款 + 启用为抵押物
    function depositAndEnable(address asset, uint amount) external;

    /// @notice 一步完成: 存入 ETH → 得到 rETH
    function depositETH() external payable;

    /// @notice 一步完成: 借款 (自动检查健康因子)
    function borrow(address asset, uint amount) external;

    /// @notice 一步完成: 还款 + 取回抵押物
    function repayAndWithdraw(
        address debtAsset, uint repayAmount,
        address collateral, uint withdrawAmount
    ) external;

    // ============ 跨模块组合操作 (核心价值) ============

    /// @notice 一步完成: 存款 → LP → 金库
    /// 用户只需持有单一 token, Router 自动:
    /// 1. 一半 swap 为另一 token
    /// 2. 添加 LP
    /// 3. LP 存入金库
    function zapIntoVault(
        address inputToken,
        uint amount,
        address vaultAddress,
        uint minLPOut
    ) external returns (uint vaultShares);

    /// @notice 一步完成: 存款 → 借贷 → 购买看跌期权保护
    function depositWithProtection(
        address collateral, uint depositAmount,
        address borrowAsset, uint borrowAmount,
        uint putStrikePrice, uint putExpiry
    ) external;

    /// @notice 一步完成: 开期货仓位 (自动将存款转为 rToken 生息保证金)
    function openFuturesWithYieldMargin(
        address marginAsset, uint marginAmount,
        address market, bool isLong, uint leverage
    ) external returns (uint positionId);

    /// @notice 一步完成: 购买折扣债券 → 锁定 REY → 获得 veREY
    function buyBondAndLock(
        uint bondId, uint amount,
        uint lockDuration  // veREY 锁定时长
    ) external returns (uint veREYAmount);
}
```

#### 用户操作对比: 无 Router vs 有 Router

| 场景 | 无 Router (直接调用核心层) | 有 Router (单笔交易) |
|------|--------------------------|---------------------|
| **存款 + LP + 金库** | 4次 approve + 3次交易 | 1次 approve + `zapIntoVault()` |
| **杠杆 LP (3x)** | 6次 approve + 5次交易 | 1次 approve + `leverageLP()` |
| **借款 + 期权保护** | 3次 approve + 3次交易 | 1次 approve + `depositWithProtection()` |
| **期货生息保证金** | 2次 approve + 2次交易 | 1次 approve + `openFuturesWithYieldMargin()` |
| **买债券 + 锁 veREY** | 3次 approve + 3次交易 | 1次 approve + `buyBondAndLock()` |

### 5.3 ReyZap — 一键组合器

> 将最常见的多步操作封装为"一键"函数, 面向非专业用户。

```solidity
/// @title ReyZap - 一键操作合约
/// @notice 面向普通用户的极简接口, 复杂逻辑完全隐藏
contract ReyZap {

    // ==========================================
    //  🟢 入门级操作 (任何人都能用)
    // ==========================================

    /// @notice 一键生息: 存入任意 token → 自动选择最优收益策略
    /// @dev 内部逻辑: 比较 ReyLend APY vs ReyVault稳健层 APY → 选高的
    function easyDeposit(
        address token,
        uint amount
    ) external returns (address strategy, uint shares);

    /// @notice 一键 LP: 只需提供单一 token → 自动 swap + 添加LP + 存入金库
    function easyLP(
        address inputToken,
        uint amount,
        address pair       // 目标交易对
    ) external returns (uint vaultShares);

    /// @notice 一键退出: 从金库/借贷/LP 中完全退出 → 返回单一 token
    function easyExit(
        address outputToken  // 想要收到的 token
    ) external returns (uint amountOut);

    // ==========================================
    //  🟡 中级操作 (需持有 veREY)
    // ==========================================

    /// @notice 一键对冲 LP: 添加 LP + 自动购买看跌期权覆盖无常损失
    function hedgedLP(
        address tokenA, address tokenB,
        uint amountA, uint amountB,
        uint hedgeRatio  // 对冲比例 (0-100%)
    ) external returns (uint lpAmount, uint optionId);

    /// @notice 一键固定收益: 存款 → 打包为债券 → 锁定固定利率
    function fixedYield(
        address token, uint amount,
        uint durationDays  // 锁定天数
    ) external returns (uint bondNFTId);

    // ==========================================
    //  🔴 高级操作 (需高 veREY)
    // ==========================================

    /// @notice 一键杠杆 LP: 闪电贷 + LP + 抵押 + 循环 → 实现目标杠杆
    function leveragedLP(
        address tokenA, address tokenB,
        uint amount,
        uint targetLeverage  // 目标杠杆倍数 (2x-10x)
    ) external returns (uint positionId);

    /// @notice 一键 Delta 中性: LP + 期货空头 → 只赚手续费不承担方向风险
    function deltaNeutralLP(
        address tokenA, address tokenB,
        uint amount
    ) external returns (uint lpPositionId, uint futuresPositionId);
}
```

### 5.4 ReyMulticall — 批量原子执行

> 类似 Uniswap V3 的 Multicall, 允许高级用户在单笔交易中自由组合任意操作。

```solidity
/// @title ReyMulticall - 批量调用器
/// @notice 将多个独立操作打包为一笔原子交易, 全部成功或全部回滚
contract ReyMulticall {

    struct Call {
        address target;      // 目标合约 (核心层或外围层)
        bytes   callData;    // 编码后的函数调用
        uint256 value;       // ETH value (如果需要)
    }

    /// @notice 批量执行多个调用 (原子性: 任一失败则全部回滚)
    function multicall(
        Call[] calldata calls
    ) external payable returns (bytes[] memory results);

    /// @notice 批量执行, 允许部分失败 (返回每个调用的成功/失败状态)
    function tryMulticall(
        Call[] calldata calls
    ) external payable returns (bool[] memory successes, bytes[] memory results);

    /// @notice 带有 deadline 的批量执行 (防止交易挂起)
    function multicallWithDeadline(
        Call[] calldata calls,
        uint256 deadline
    ) external payable returns (bytes[] memory results);
}
```

**使用示例 — 高级用户通过 Multicall 构建自定义策略:**

```javascript
// 前端 JS: 一笔交易完成 "杠杆 LP + 期权保护 + veREY 锁定"
const calls = [
  // Step 1: 存入 ETH 到 ReyLend
  { target: reyLend, callData: encodeFn('deposit', [ETH, amount]) },
  // Step 2: 用 rETH + ETH 添加 LP
  { target: reySwap, callData: encodeFn('addLiquidity', [...]) },
  // Step 3: LP Token 抵押到 ReyLend
  { target: reyLend, callData: encodeFn('depositCollateral', [lpToken, lpAmount]) },
  // Step 4: 借出 USDC
  { target: reyLend, callData: encodeFn('borrow', [USDC, borrowAmount]) },
  // Step 5: 买看跌期权保护
  { target: reyOptions, callData: encodeFn('buyPut', [ETH, strike, expiry]) },
  // Step 6: 锁定 REY 为 veREY
  { target: veREY, callData: encodeFn('lock', [reyAmount, 365 days]) },
];

await reyMulticall.multicall(calls);
// 6 步操作 → 1 笔交易 → 原子执行
```

### 5.5 ReyPositionHelper — 头寸管理助手

> 管理用户跨模块的复合头寸, 提供一键开仓/平仓/迁移/再平衡。

```solidity
contract ReyPositionHelper {

    /// @notice 一键平仓: 自动解除所有关联头寸
    /// @dev 内部: 平期货 → 行权期权 → 取回抵押物 → 撤LP → 还款 → 返还资产
    function closeAllPositions(
        address user,
        address outputToken  // 最终想收到的 token
    ) external returns (uint totalOutput);

    /// @notice 紧急平仓: 健康因子危险时一键去杠杆
    /// @dev 内部: 部分平仓 → 还款 → 恢复健康因子到安全水平
    function emergencyDeleverage(
        address user,
        uint targetHealthFactor  // 目标健康因子 (如 1.5)
    ) external;

    /// @notice 头寸迁移: 将整个头寸从一个策略迁移到另一个
    function migratePosition(
        uint positionId,
        address fromVault,
        address toVault
    ) external;

    /// @notice 查询用户在所有模块的总头寸概览
    function getPortfolioOverview(
        address user
    ) external view returns (PortfolioView memory);

    struct PortfolioView {
        uint totalValueUSD;        // 总资产 (USD)
        uint totalDebtUSD;         // 总负债
        uint netWorthUSD;          // 净值
        uint healthFactor;         // 综合健康因子
        uint veREYBalance;         // veREY 余额
        uint leverageLevel;        // 当前有效杠杆
        LendPosition[] lends;      // 借贷头寸
        LPPosition[] lps;          // LP 头寸
        VaultPosition[] vaults;    // 金库头寸
        FuturesPosition[] futures; // 期货头寸
        OptionsPosition[] options; // 期权头寸
        BondPosition[] bonds;      // 债券头寸
    }
}
```

### 5.6 ReyAccountManager — 账户管理 + Permit2

> 统一授权管理, 用户只需 approve 一次, 所有模块共享授权。

```solidity
contract ReyAccountManager {

    /// @notice 一次性授权: 用户只需 approve 此合约
    ///         此合约再代理授权给所有核心模块
    function approveAll(address token) external;

    /// @notice 吊销所有授权
    function revokeAll(address token) external;

    /// @notice Permit2 支持: 通过签名授权, 无需链上 approve 交易
    function permitAndExecute(
        PermitSingle calldata permit,
        bytes calldata signature,
        bytes calldata routerCallData  // 要执行的 Router 操作
    ) external;

    /// @notice 子账户: 创建隔离的子账户用于不同策略
    function createSubAccount(
        string calldata label  // "杠杆账户", "稳健账户" 等
    ) external returns (address subAccount);

    /// @notice 设置子账户操作限额
    function setSubAccountLimits(
        address subAccount,
        uint maxBorrowUSD,
        uint maxLeverageRatio
    ) external;
}
```

### 5.7 操作复杂度总览

| 用户级别 | 面向合约 | 操作方式 | 复杂度 |
|---------|---------|---------|--------|
| 🟢 **入门用户** | ReyZap | `easyDeposit()` / `easyLP()` / `easyExit()` | ⭐ 极简 |
| 🟡 **中级用户** | ReyRouter | 选择具体操作, 如 `zapIntoVault()` / `depositWithProtection()` | ⭐⭐ 简单 |
| 🔴 **高级用户** | ReyMulticall | 自由组合任意操作, 批量原子执行 | ⭐⭐⭐ 灵活 |
| ⚫ **开发者/协议** | 核心层合约 | 直接调用单一模块的原子函数 | ⭐⭐⭐⭐ 完整 |

```
用户技能 ↑                直接调用核心层 (开发者)
                         ╱
         高级 ─── ReyMulticall (自由组合)
                ╱
         中级 ─── ReyRouter (预制组合操作)
              ╱
         入门 ─── ReyZap (一键傻瓜式操作)

操作灵活性 →

关键: 每一层都是上一层的超集
ReyZap 内部调用 ReyRouter, ReyRouter 内部调用核心层
```

---

## 6. 模块联动关系图

```
                        ┌──────────┐
                  ┌────→│ ReyDAO   │←────┐
                  │     │ (治理)   │     │
                  │     └──┬──┬────┘     │
          治理所有参数  │  │  │  veREY分红 │
                  │     │  │            │
    ┌─────────────┼─────┘  │   ┌────────┘
    │             │        │   │
    ▼             ▼        ▼   │
┌──────────┐ ┌──────────┐ ┌───┴──────┐
│ ReySwap  │ │ ReyLend  │ │ ReyVault │
│  (DEX)   │←│→(借贷)   │←│→ (金库)  │
└──┬──┬────┘ └──┬──┬────┘ └──┬──┬────┘
   │  │         │  │         │  │
   │  │    LP抵押│  │rToken  │  │策略
   │  │         │  │复利     │  │收益
   │  │         │  │         │  │
┌──▼──▼────┐ ┌──▼──▼────┐ ┌──▼──▼────┐
│ReyLever  │ │ReyOption │ │ReyFuture │
│ (杠杆)   │←│→(期权)   │←│→(期货)   │
└──┬───────┘ └──┬───────┘ └──┬───────┘
   │            │            │
   │   杠杆对冲  │ 结构化产品  │
   │            │            │
   └────────────┼────────────┘
                │
         ┌──────▼──────┐
         │  ReyBonds   │
         │  (债券)     │
         │ 固定收益层   │
         └─────────────┘

联动总结:
─────────────────────────────────────────────
• ReySwap LP → ReyLend 抵押物 → 借出资产 → 再LP (杠杆循环)
• ReyLend rToken → ReyFutures 生息保证金
• ReyVault 使用 ReySwap LP + ReyLend 存款 + ReyOptions 对冲
• ReyBonds 将金库/LP稳定收益打包为固定利率产品
• ReyOptions 为 ReyLend 提供清算保险
• ReyFutures 为 ReyVault 提供 Delta 对冲
• ReyDAO 治理所有模块参数
• veREY 在所有模块中提供特权
```

---

## 7. 用户旅程示例

### 旅程 A: 稳健收益者 (入门级)

```
步骤1: 存入 10,000 USDC → ReyLend → 获得 10,000 rUSDC (年化 5%)
步骤2: 用 rUSDC 购买 3 月期稳定债券 → ReyBonds (年化 4% 固定)
步骤3: 获得的 REY 奖励 → 锁定为 veREY (1年)
步骤4: veREY 享受借贷利率折扣 + 协议分红

总收益 = 借贷利息 + 债券利息 + REY 挖矿 + 协议分红
使用模块: ReyLend + ReyBonds + veREY(DAO)
迁移成本: veREY 锁定1年 ❌ 无法轻易离开
```

### 旅程 B: LP 矿工 (中级)

```
步骤1: 提供 ETH/USDC 流动性 → ReySwap → 获得 LP Token
步骤2: LP Token → ReyVault 增长层 → 自动复利手续费
步骤3: 锁定 REY → veREY → 获得 2.5x 挖矿加速
步骤4: 用部分收益购买 ETH 看跌期权 → ReyOptions → 对冲无常损失
步骤5: DAO 量表投票 → 引导更多奖励到自己的 LP 池

总收益 = 交易手续费 + 挖矿奖励(加速) + 协议分红
对冲   = 看跌期权覆盖无常损失
使用模块: ReySwap + ReyVault + ReyOptions + ReyDAO
迁移成本: veREY锁定 + LP位置 + 期权持仓 ❌❌ 很难离开
```

### 旅程 C: 杠杆交易者 (高级)

```
步骤1: 存入 ETH → ReyLend → 获得 rETH
步骤2: rETH + 自有 ETH → ReySwap ETH/USDC LP
步骤3: LP Token → ReyLend 抵押 → 借出 USDC
步骤4: USDC → 再次 LP → 实现 3x 杠杆 LP (通过 ReyLeverage 一键完成)
步骤5: 开 ETH/USDC 空头期货 → ReyFutures → 对冲方向性风险
步骤6: 买入ETH看跌期权 → ReyOptions → 保护清算线
步骤7: 锁定100,000 veREY → 20x杠杆上限 + 清算保护

总收益 = 3x 交易手续费 + 3x 挖矿奖励 + 借贷利差 + 期货资金费率
风控   = 期货对冲 + 看跌期权 + 清算宽限期
使用模块: 全部8个模块
迁移成本: 极高 ❌❌❌ 完全绑定在协议生态中
```

### 旅程 D: DAO 鲸鱼 (治理级)

```
步骤1: 购买大量 REY 通过 ReyBonds 折扣债券
步骤2: 锁定 REY 4年 → 获得最大 veREY 权重
步骤3: 量表投票 → 引导 REY 排放到自己 LP 的池
步骤4: 接受外部协议贿赂 → 投票引导流动性
步骤5: 信用委托 → 将借贷额度委托给可信地址 → 赚取委托费
步骤6: 协议分红 → 50% 协议收入按 veREY 比例分配
步骤7: 参与治理 → 调整利率、清算参数 → 优化自己的仓位

收入来源 = LP收益 + 加速挖矿 + 贿赂收入 + 委托费 + 协议分红
权力     = 参数控制 + 排放控制 + 新资产审批
使用模块: 全部模块 (以 ReyDAO 为核心)
迁移成本: 4年锁定 + 权力网络 ❌❌❌❌ 不可能离开
```

---

## 8. 风控体系

### 7.1 分层风控

```
┌─────────────────────────────────────────────┐
│              风控层级                        │
├─────────────────────────────────────────────┤
│                                             │
│  L1: 参数层风控                              │
│  ├── LTV 上限 (每个资产独立设置)              │
│  ├── 借款上限 (全局 + 单资产 + 单用户)        │
│  ├── 杠杆上限 (veREY 等级约束)               │
│  └── 期权/期货 OI 上限                       │
│                                             │
│  L2: 预言机层风控                             │
│  ├── Chainlink + ReySwap TWAP 双预言机       │
│  ├── 价格偏差 > 5% 触发断路器                 │
│  └── 喂价延迟保护 (心跳检查)                  │
│                                             │
│  L3: 清算层风控                              │
│  ├── 荷兰式拍卖清算 (价格递减)                │
│  ├── veREY 清算宽限期                        │
│  ├── 坏账社会化 (保险基金 → 全局分摊)         │
│  └── 清算奖励激励                            │
│                                             │
│  L4: 紧急层风控                              │
│  ├── 多签紧急暂停 (3/5 多签)                  │
│  ├── 模块级熔断 (单模块可独立暂停)             │
│  ├── 全局熔断 (极端情况冻结所有操作)           │
│  └── 时间锁治理 (重大变更 48h 延迟)           │
│                                             │
│  L5: 经济层风控                              │
│  ├── 安全基金 (清算罚金 + 协议收入的 10%)      │
│  ├── 债券储备金                              │
│  └── REY 回购销毁 (通缩机制)                  │
│                                             │
└─────────────────────────────────────────────┘
```

### 7.2 风险隔离

虽然模块高度联动, 但必须防止风险连锁传导:

| 隔离机制 | 描述 |
|---------|------|
| 模块级暂停 | 任何模块可独立暂停, 不影响其他模块 |
| 抵押物折扣 | LP Token/rToken 作为抵押物有额外折扣 (haircut) |
| 清算瀑布 | 清算依次消耗: 用户保证金 → 保险基金 → 协议金库 → 社会化分摊 |
| 敞口上限 | 每个模块对其他模块的依赖有最大敞口限制 |
| 价格断路器 | 价格异常波动时暂停依赖价格的操作 |

---

## 9. 合约架构

### 8.1 目录结构 & 升级标识

> **图例**: 🔄 = 可升级合约 (UUPS Proxy) | 🔒 = 不可变合约 (Immutable) | 🔀 = 可替换合约 (无状态, 部署新版本即可)

```
src/
├── core/                                    # 核心基础设施
│   ├── 🔒 ReyToken.sol                     # REY ERC-20 代币
│   ├── 🔄 VeREY.sol                        # 投票托管代币 (ERC-20 + 锁定逻辑)
│   ├── 🔄 PriceOracle.sol                  # 统一预言机 (Chainlink + TWAP)
│   ├── 🔄 RiskEngine.sol                   # 风控引擎 (参数 + 熔断)
│   └── 🔄 FeeCollector.sol                 # 手续费收集与分配
│
├── dex/                                     # ReySwap (UniswapV2)
│   ├── 🔒 ReyFactory.sol                   # 交易对工厂
│   ├── 🔒 ReyPair.sol                      # 交易对 (AMM)
│   ├── 🔀 ReyRouter.sol                    # 路由 (多跳交易)
│   └── 🔄 LiquidityMining.sol              # 流动性挖矿 + veREY 加速
│
├── lending/                                 # ReyLend (Aave-style)
│   ├── 🔄 LendingPool.sol                  # 借贷池核心
│   ├── 🔄 RToken.sol                       # 生息代币 (rETH, rUSDC...)
│   ├── 🔄 DebtToken.sol                    # 债务代币
│   ├── 🔀 InterestRateModel.sol            # 利率模型
│   ├── 🔄 CreditDelegation.sol             # 信用委托
│   └── 🔄 LiquidationEngine.sol            # 清算引擎
│
├── vault/                                   # ReyVault
│   ├── 🔄 VaultFactory.sol                 # 金库工厂
│   ├── 🔄 BaseVault.sol                    # 基础金库 (ERC-4626)
│   ├── 🔄 StrategyManager.sol              # 策略管理器
│   └── strategies/                          # 策略合约
│       ├── 🔀 LendingStrategy.sol          # 借贷生息策略
│       ├── 🔀 LPCompoundStrategy.sol       # LP 自动复利策略
│       └── 🔀 LeveragedLPStrategy.sol      # 杠杆 LP 策略
│
├── leverage/                                # ReyLeverage
│   ├── 🔄 LeverageEngine.sol               # 杠杆引擎 (路由 + 闪电贷)
│   ├── 🔄 PositionManager.sol              # 头寸管理
│   └── 🔄 LeverageTiers.sol                # veREY 杠杆等级
│
├── options/                                 # ReyOptions
│   ├── 🔄 OptionsMarket.sol                # 期权市场核心
│   ├── 🔀 OptionsPricing.sol               # 定价模型
│   ├── 🔄 OptionsSettlement.sol             # 结算引擎
│   └── 🔄 ProtectivePut.sol                # 保护性看跌集成
│
├── futures/                                 # ReyFutures
│   ├── 🔄 PerpetualMarket.sol              # 永续合约核心
│   ├── 🔀 FundingRate.sol                  # 资金费率计算
│   ├── 🔄 MarginManager.sol                # 保证金管理 (支持 rToken)
│   └── 🔄 FuturesLiquidation.sol           # 期货清算
│
├── bonds/                                   # ReyBonds
│   ├── 🔄 BondFactory.sol                  # 债券工厂
│   ├── 🔒 BondNFT.sol                      # 债券 NFT (ERC-721)
│   ├── 🔀 BondPricer.sol                   # 债券定价
│   └── 🔄 ProtocolOwnedLiquidity.sol       # 协议自有流动性
│
├── governance/                              # ReyDAO
│   ├── 🔄 Governor.sol                     # 治理核心 (提案 + 投票)
│   ├── 🔄 GaugeController.sol              # 量表控制器 (排放分配)
│   ├── 🔒 TimeLock.sol                     # 时间锁
│   └── 🔄 BribeMarket.sol                  # 贿赂市场
│
├── periphery/                                # 外围层 (用户入口)
│   ├── 🔀 ReyRouter.sol                    # 一站式路由 (类 Uniswap Router02)
│   ├── 🔀 ReyZap.sol                       # 一键组合器 (傻瓜式操作)
│   ├── 🔀 ReyMulticall.sol                 # 批量原子调用
│   ├── 🔀 ReyPositionHelper.sol            # 头寸管理助手
│   └── 🔄 ReyAccountManager.sol            # 账户管理 + Permit2
│
├── proxy/                                   # 代理基础设施
│   ├── UUPSProxy.sol                        # UUPS 代理合约
│   └── ProxyAdmin.sol                       # 代理管理 (TimeLock 控制)
│
└── interfaces/                              # 接口定义
    ├── IReySwap.sol
    ├── IReyLend.sol
    ├── IReyVault.sol
    ├── IReyLeverage.sol
    ├── IReyOptions.sol
    ├── IReyFutures.sol
    ├── IReyBonds.sol
    ├── IReyDAO.sol
    └── IReyRouter.sol
```

### 8.2 升级策略详解

#### 三种合约类型的设计理由

| 类型 | 标识 | 数量 | 设计理由 |
|------|------|------|---------|
| **可升级 (UUPS Proxy)** | 🔄 | 22 个 | 持有用户状态 + 复杂业务逻辑会演进, 必须在**保留状态**的前提下升级逻辑 |
| **不可变 (Immutable)** | 🔒 | 5 个 | 信任关键合约, 不可变性是安全基石, 部署即终态 |
| **可替换 (Replaceable)** | 🔀 | 7 个 | 无状态/纯计算合约, 部署新版本后在父合约中更新引用即可 |

#### 🔄 可升级合约 — UUPS Proxy 模式

采用 [UUPS (ERC-1822)](https://eips.ethereum.org/EIPS/eip-1822) 代理模式, 而非 Transparent Proxy:

```solidity
// 升级控制: 只有 TimeLock (DAO治理) 可以触发升级
contract LendingPool is UUPSUpgradeable, OwnableUpgradeable {

    /// @dev 升级权限: 仅 TimeLock 合约可调用
    function _authorizeUpgrade(address newImplementation)
        internal
        override
        onlyOwner  // owner = TimeLock 合约
    {
        // 可选: 验证新实现合约的兼容性
        require(
            IVersioned(newImplementation).version() > version(),
            "Must upgrade to higher version"
        );
    }
}
```

**升级流程 (需经过 DAO 治理):**

```
1. 开发团队提交新实现合约
2. DAO 提案: 调用 proxy.upgradeToAndCall(newImpl, data)
3. veREY 投票 (需 > 66% 通过)
4. TimeLock 48小时延迟执行
5. 升级生效, 用户状态完整保留
```

**适用合约及升级原因:**

| 合约 | 升级原因 |
|------|---------|
| VeREY | 锁定逻辑可能增加新的锁定期限、衰减曲线调整 |
| PriceOracle | 新增预言机数据源、调整 TWAP 窗口 |
| RiskEngine | 风控参数模型演进、新增熔断规则 |
| FeeCollector | 手续费分配比例调整、新增分配目标 |
| LendingPool | 借贷逻辑核心, 利率联动、清算逻辑会持续优化 |
| RToken / DebtToken | 生息/计息逻辑可能调整 (rebase 机制迭代) |
| CreditDelegation | 委托规则演进 |
| LiquidationEngine | 清算拍卖机制可能切换 (荷兰式 → 英式) |
| LiquidityMining | 挖矿奖励计算、veREY 加速曲线调整 |
| VaultFactory / BaseVault | 金库类型扩展、ERC-4626 兼容性升级 |
| StrategyManager | 策略准入/退出逻辑演进 |
| LeverageEngine | 杠杆路由逻辑、闪电贷集成方式变更 |
| PositionManager | 头寸管理逻辑复杂, 需保留用户头寸状态 |
| LeverageTiers | veREY 等级阶梯可能调整 |
| OptionsMarket | 期权类型扩展 (欧式 → 美式)、定价模型切换 |
| OptionsSettlement | 结算路由优化 |
| ProtectivePut | 自动对冲逻辑演进 |
| PerpetualMarket | 永续合约核心逻辑持续迭代 |
| MarginManager | 保证金类型扩展、风控规则变更 |
| FuturesLiquidation | 清算逻辑优化 |
| BondFactory | 新债券类型支持 |
| ProtocolOwnedLiquidity | POL 策略演进 |
| Governor | 治理机制可能升级 (新增投票类型) |
| GaugeController | 量表投票权重计算调整 |
| BribeMarket | 贿赂市场机制迭代 |

#### 🔒 不可变合约 — 部署即终态

| 合约 | 不可变原因 |
|------|-----------|
| **ReyToken** | ERC-20 代币合约, 供应量/转账逻辑不可变是**用户信任的基石** |
| **ReyFactory** | UniswapV2 工厂, `create2` 确定性部署交易对, 改动会破坏地址预测 |
| **ReyPair** | AMM 交易对核心, `x*y=k` 逻辑简单且经过充分验证, 不需要升级 |
| **BondNFT** | ERC-721 标准, 债券数据上链后不可变保证持有者权益 |
| **TimeLock** | 时间锁是**所有升级的守门人**, 它自身必须不可变, 否则安全体系崩塌 |

#### 🔀 可替换合约 — 无状态, 部署新版本替换

| 合约 | 替换方式 |
|------|---------|
| **ReyRouter** | 无状态路由器, 部署新版本后前端切换调用地址即可 |
| **InterestRateModel** | 纯计算合约, LendingPool 通过 `setInterestRateModel()` 切换 |
| **OptionsPricing** | 纯定价计算, OptionsMarket 通过 `setPricingModel()` 切换 |
| **FundingRate** | 纯计算合约, PerpetualMarket 通过 `setFundingRateModel()` 切换 |
| **BondPricer** | 纯定价计算, BondFactory 通过 `setBondPricer()` 切换 |
| **LendingStrategy** | 金库策略可通过 StrategyManager 注册/注销, 不影响金库状态 |
| **LPCompoundStrategy** | 同上 |
| **LeveragedLPStrategy** | 同上 |

> ⚠️ **所有可替换合约的切换操作都必须经过 DAO 投票 + TimeLock 48h 延迟**

#### 升级安全保障

```
┌──────────────────────────────────────────────────────┐
│                   升级安全架构                         │
├──────────────────────────────────────────────────────┤
│                                                      │
│  1. 权限控制                                          │
│     └── 所有 UUPS Proxy 的 owner = TimeLock 合约      │
│         └── TimeLock 的 proposer = Governor 合约       │
│             └── Governor 的投票权 = veREY 持有者        │
│                                                      │
│  2. 时间延迟                                          │
│     ├── 常规升级: 48 小时延迟                           │
│     └── 紧急升级: 24 小时延迟 (需 3/5 多签 + 80% 投票)  │
│                                                      │
│  3. 版本控制                                          │
│     ├── 每个可升级合约实现 IVersioned 接口               │
│     ├── 版本号只能递增, 不能降级                        │
│     └── 升级时触发 Upgraded(oldVersion, newVersion) 事件│
│                                                      │
│  4. 存储兼容                                          │
│     ├── 使用 OpenZeppelin storage gaps                 │
│     ├── 新版本只能追加存储变量, 不能修改/删除             │
│     └── 部署前通过 OZ Upgrade Plugin 自动校验            │
│                                                      │
│  5. 回滚机制                                          │
│     ├── 保留前 3 个版本的实现地址                        │
│     └── 紧急情况可回滚到上一版本 (需多签 + 投票)          │
│                                                      │
└──────────────────────────────────────────────────────┘
```

### 8.3 关键依赖关系

```solidity
// 示例: 模块间依赖注入
contract LendingPool {
    IReySwap public reySwap;         // 清算路由
    IPriceOracle public oracle;       // 价格预言机
    IVeREY public veREY;             // 利率折扣 + 清算宽限
    IOptionsMarket public options;    // 保护性看跌
    IRiskEngine public riskEngine;    // 风控参数
}

contract PerpetualMarket {
    IReySwap public reySwap;         // 指数价格
    ILendingPool public lendingPool; // rToken 保证金
    IVeREY public veREY;             // 杠杆等级
    IRiskEngine public riskEngine;    // 风控
}
```

---

## 10. 开发与部署

### 9.1 技术栈

| 组件 | 技术 |
|------|------|
| 智能合约 | Solidity 0.8.20+, Foundry |
| 预言机 | Chainlink Price Feeds + 内部 TWAP |
| 前端 | Next.js + ethers.js + wagmi |
| 索引 | The Graph (Subgraph) |
| 测试 | Forge Test + Invariant Testing |

### 9.2 构建与测试

```shell
# 构建
forge build

# 运行测试
forge test

# 运行带详细输出的测试
forge test -vvvv

# Gas 快照
forge snapshot

# 部署到本地网络
anvil &
forge script script/Deploy.s.sol:DeployScript --rpc-url http://localhost:8545 --broadcast

# 部署到测试网
forge script script/Deploy.s.sol:DeployScript --rpc-url <your_rpc_url> --private-key <your_private_key> --broadcast
```

### 9.3 开发路线图

```
Phase 1 (Month 1-2): 核心基础设施
├── REY Token + veREY
├── PriceOracle
├── RiskEngine
└── FeeCollector

Phase 2 (Month 2-4): DEX + 借贷
├── ReySwap (完整 UniswapV2 实现)
├── ReyLend (借贷池 + 利率模型 + 清算)
└── rToken + LP Token 互通

Phase 3 (Month 4-6): 金库 + 杠杆
├── ReyVault (三层金库 + 策略管理)
├── ReyLeverage (杠杆引擎 + veREY 等级)
└── 策略合约 (借贷/LP/杠杆策略)

Phase 4 (Month 6-9): 衍生品
├── ReyOptions (期权市场 + 保护性看跌)
├── ReyFutures (永续合约 + 生息保证金)
└── 结构化产品组合

Phase 5 (Month 9-11): 债券 + 治理
├── ReyBonds (债券 NFT + POL)
├── ReyDAO (Governor + Gauge + TimeLock)
└── 贿赂市场

Phase 6 (Month 11-12): 集成 + 审计
├── 全模块集成测试
├── Invariant Testing
├── 外部审计
└── 主网部署
```

---

## 📊 联动总结: 为什么用户离不开

```
用户存入资产
    │
    ▼
存入 ReyLend → 获得 rToken (生息) → 同时这些 rToken 可以:
    ├── 作为 ReySwap LP 的流动性 → 赚交易手续费
    ├── 作为 ReyFutures 保证金 → 赚资金费率
    ├── 存入 ReyVault → 自动复利
    └── 购买 ReyBonds → 锁定固定收益
          │
          ▼
    获得 REY 奖励 → 锁定 veREY → 解锁:
    ├── 借贷利率折扣 (ReyLend)
    ├── 挖矿加速 2.5x (ReySwap)
    ├── 高杠杆权限 (ReyLeverage)
    ├── 期权保费折扣 (ReyOptions)
    ├── 清算保护 (ReyLend + ReyLeverage)
    ├── 高级策略 (ReyVault)
    ├── 治理投票权 (ReyDAO)
    └── 协议分红 (全局)

最终效果:
┌──────────────────────────────────────────┐
│  用户的 1 份资产 → 在 5+ 个模块中产生收益   │
│  用户的 veREY → 在 8 个模块中享有特权       │
│  退出任何一个模块 → 损失其他所有模块的联动收益│
│                                          │
│  → 极高的迁移成本 → 极强的用户粘度          │
└──────────────────────────────────────────┘
```

---

## License

MIT

---

> Built with ❤️ by the ReyFi team
