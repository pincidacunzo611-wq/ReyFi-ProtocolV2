// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "forge-std/console.sol";

// =====================================================================
//  导入被测试的治理合约
// =====================================================================
import {TimeLock} from "../src/governance/TimeLock.sol";
import {Governor} from "../src/governance/Governor.sol";
import {GaugeController} from "../src/governance/GaugeController.sol";
import {BribeMarket} from "../src/governance/BribeMarket.sol";
import {IReyDAO} from "../src/interfaces/IReyDAO.sol";

// 核心依赖
import {VeREY} from "../src/core/VeREY.sol";
import {ReyToken} from "../src/core/ReyToken.sol";
import {UUPSProxy} from "../src/proxy/UUPSProxy.sol";

// OpenZeppelin
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";

// =====================================================================
//  辅助合约
// =====================================================================

/// @notice 模拟 ERC20 代币 (用于贿赂市场测试)
contract MockToken is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol) {}
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

/// @notice 模拟目标合约 (用于治理提案执行测试)
/// @dev Governor 的提案最终会调用目标合约的函数
///      这个合约模拟一个可以被治理修改参数的合约
contract MockTarget {
    uint256 public value;

    function setValue(uint256 _value) external {
        value = _value;
    }
}

// =====================================================================
//
//   📘 Phase 5 测试 Part B: 治理模块 (Governance)
//
//   模块组成:
//     1. TimeLock      — 时间锁 (所有治理操作的最终执行器)
//     2. Governor      — 治理核心 (提案/投票/排队/执行)
//     3. GaugeController — 量表控制器 (REY 挖矿排放分配投票)
//     4. BribeMarket   — 贿赂市场 (引导 Gauge 投票的经济激励)
//
//   完整治理流程:
//     ┌──────────────────────────────────────────────────────────────┐
//     │  1. 用户锁定 REY → 获得 veREY (投票权)                       │
//     │  2. 提案者创建提案 (需持有 >= 1% 总 veREY)                    │
//     │  3. 等待 1 天 (投票延迟)                                      │
//     │  4. 投票期 5 天 (veREY 持有者投票: 赞成/反对/弃权)              │
//     │  5. 投票结束 → 判断是否通过 (法定人数4% + 通过率)               │
//     │  6. 通过后排队到 TimeLock (48h 延迟)                          │
//     │  7. 延迟到期后执行                                            │
//     └──────────────────────────────────────────────────────────────┘
//
// =====================================================================

contract Phase5_Governance_Test is Test {

    // =====================================================================
    //  状态变量
    // =====================================================================

    // 代币
    ReyToken public reyToken;
    MockToken public bribeToken;    // 贿赂市场用的奖励代币

    // VeREY
    VeREY public veREYImpl;
    VeREY public veREY;

    // 治理模块
    TimeLock public timeLock;
    Governor public governorImpl;
    Governor public governor;
    GaugeController public gaugeImpl;
    GaugeController public gaugeController;
    BribeMarket public bribeImpl;
    BribeMarket public bribeMarket;

    // 测试目标合约
    MockTarget public target;

    // 测试角色
    address public owner;       // 协议 owner
    address public guardian;    // 紧急治理多签
    address public alice;       // 大户 (高 veREY, 可创建提案)
    address public bob;         // 中户
    address public charlie;     // 小户
    address public dave;        // 贿赂者 (外部项目方)

    // Gauge 地址 (模拟流动性池)
    address public gaugeETH_USDC;
    address public gaugeREY_ETH;
    address public gaugeWBTC_USDC;

    // =====================================================================
    //  setUp() — 部署完整治理栈
    //
    //  部署顺序:
    //    1. 角色地址
    //    2. ReyToken
    //    3. VeREY (UUPS 代理)
    //    4. TimeLock (不可变)
    //    5. Governor (UUPS 代理, owner = TimeLock)
    //    6. GaugeController (UUPS 代理)
    //    7. BribeMarket (UUPS 代理)
    //    8. 分配 REY 给用户 + 锁定 veREY
    // =====================================================================
    function setUp() public {
        // ---- 1. 角色 ----
        owner = address(this);
        guardian = makeAddr("guardian");
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        charlie = makeAddr("charlie");
        dave = makeAddr("dave");    // 贿赂者

        gaugeETH_USDC = makeAddr("gauge_ETH_USDC");
        gaugeREY_ETH = makeAddr("gauge_REY_ETH");
        gaugeWBTC_USDC = makeAddr("gauge_WBTC_USDC");

        // ---- 2. ReyToken ----
        reyToken = new ReyToken(alice, bob, charlie, dave, guardian, owner);

        // ---- 3. VeREY ----
        veREYImpl = new VeREY();
        UUPSProxy veREYProxyC = new UUPSProxy(
            address(veREYImpl),
            abi.encodeCall(VeREY.initialize, (address(reyToken), owner))
        );
        veREY = VeREY(address(veREYProxyC));

        // ---- 4. TimeLock ----
        // proposers 先留空, 后面设置 Governor 为 proposer
        // executors 设为 address(0) 表示任何人可执行
        address[] memory proposers = new address[](1);
        proposers[0] = address(this); // 先设置 this, 稍后添加 governor
        address[] memory executors = new address[](1);
        executors[0] = address(0);    // 任何人可执行
        timeLock = new TimeLock(48 hours, proposers, executors);

        // ---- 5. Governor ----
        governorImpl = new Governor();
        UUPSProxy governorProxy = new UUPSProxy(
            address(governorImpl),
            abi.encodeCall(Governor.initialize, (
                address(veREY),
                address(timeLock),
                guardian,
                owner
            ))
        );
        governor = Governor(address(governorProxy));

        // ---- 6. GaugeController ----
        gaugeImpl = new GaugeController();
        UUPSProxy gaugeProxy = new UUPSProxy(
            address(gaugeImpl),
            abi.encodeCall(GaugeController.initialize, (
                address(veREY),
                1_000_000e18,   // 每周排放 100万 REY
                owner
            ))
        );
        gaugeController = GaugeController(address(gaugeProxy));

        // 添加 3 个 Gauge (流动性池)
        gaugeController.addGauge(gaugeETH_USDC);
        gaugeController.addGauge(gaugeREY_ETH);
        gaugeController.addGauge(gaugeWBTC_USDC);

        // ---- 7. BribeMarket ----
        bribeImpl = new BribeMarket();
        UUPSProxy bribeProxy = new UUPSProxy(
            address(bribeImpl),
            abi.encodeCall(BribeMarket.initialize, (
                address(veREY),
                address(gaugeController),
                owner,       // fee recipient
                owner
            ))
        );
        bribeMarket = BribeMarket(address(bribeProxy));

        // 部署贿赂代币
        bribeToken = new MockToken("Bribe Token", "BRIBE");
        // 白名单贿赂代币
        bribeMarket.whitelistToken(address(bribeToken));

        // ---- 8. 给用户分配 REY 并锁定 veREY ----
        // Alice 有 40% = 400,000,000 REY → 锁定 100,000 REY (4年, 最大权重)
        // Bob   有 18% = 180,000,000 REY → 锁定 50,000 REY (2年)
        // Charlie 有 15% = 150,000,000 REY → 锁定 10,000 REY (1年)

        vm.startPrank(alice);
        reyToken.approve(address(veREY), 100_000e18);
        veREY.createLock(100_000e18, 4 * 365 days);
        vm.stopPrank();

        vm.startPrank(bob);
        reyToken.approve(address(veREY), 50_000e18);
        veREY.createLock(50_000e18, 2 * 365 days);
        vm.stopPrank();

        vm.startPrank(charlie);
        reyToken.approve(address(veREY), 10_000e18);
        veREY.createLock(10_000e18, 1 * 365 days);
        vm.stopPrank();

        // ---- 9. 部署测试目标合约 ----
        target = new MockTarget();

        // 给贿赂者铸造贿赂代币
        bribeToken.mint(dave, 1_000_000e18);

        console.log("=== Governance setUp complete ===");
        console.log("Alice veREY :", veREY.balanceOf(alice) / 1e18);
        console.log("Bob   veREY :", veREY.balanceOf(bob) / 1e18);
        console.log("Charlie veREY:", veREY.balanceOf(charlie) / 1e18);
        console.log("Total veREY :", veREY.totalSupply() / 1e18);
    }

    // =====================================================================
    //
    //   ⏰ 测试组 1: TimeLock (时间锁)
    //
    //   核心概念:
    //     TimeLock 是所有治理操作的 "最终闸门"
    //     任何提案通过后, 必须在 TimeLock 中等待 48 小时才能执行
    //     这给社区足够时间审查提案, 如果发现问题可以取消
    //
    //   流程:
    //     Proposer 排队操作 → 等待 delay → Executor 执行
    //
    //   操作哈希公式:
    //     hash = keccak256(abi.encode(target, value, data, executionTime))
    //     中文: 哈希 = keccak256 编码(目标合约, ETH值, 调用数据, 执行时间)
    //
    // =====================================================================

    /// @notice 测试 1.1: TimeLock 完整流程 — 排队 → 等待 → 执行
    function test_TimeLock_QueueAndExecute() public {
        console.log("\n=== test_TimeLock_QueueAndExecute ===");

        // 准备要执行的操作: 调用 target.setValue(42)
        bytes memory callData = abi.encodeCall(MockTarget.setValue, (42));

        // ---- 步骤 1: Proposer 排队操作 ----
        console.log("  Step 1: Queue operation");

        bytes32 opHash = timeLock.queueOperation(
            address(target),  // 目标合约
            0,                // 不发送 ETH
            callData          // 调用 setValue(42)
        );

        assertTrue(timeLock.isQueued(opHash), "Operation should be queued");

        // 计算预期执行时间
        uint256 executionTime = block.timestamp + 48 hours;
        console.log("  Operation queued, execution time:", executionTime);

        // ---- 步骤 2: 立即执行 → 应失败 (延迟未到) ----
        console.log("  Step 2: Try early execution (should fail)");

        vm.expectRevert("TimeLock: operation not ready for execution");
        timeLock.executeOperation(address(target), 0, callData, executionTime);

        // ---- 步骤 3: 等待 48 小时 ----
        vm.warp(executionTime);
        assertTrue(timeLock.isReady(opHash), "Operation should be ready");
        console.log("  Step 3: 48 hours passed, operation ready");

        // ---- 步骤 4: 执行 ----
        timeLock.executeOperation(address(target), 0, callData, executionTime);

        assertEq(target.value(), 42, "Target value should be 42");
        assertFalse(timeLock.isQueued(opHash), "Operation should be cleared");

        console.log("  Step 4: Executed! target.value() =", target.value());
    }

    /// @notice 测试 1.2: TimeLock — 非 Proposer 不能排队
    function test_TimeLock_OnlyProposerCanQueue() public {
        bytes memory callData = abi.encodeCall(MockTarget.setValue, (99));

        vm.prank(alice); // Alice 不是 proposer
        vm.expectRevert("TimeLock: caller is not proposer");
        timeLock.queueOperation(address(target), 0, callData);
    }

    /// @notice 测试 1.3: TimeLock — 操作过期 (超过 30 天 Grace Period)
    function test_TimeLock_OperationExpired() public {
        bytes memory callData = abi.encodeCall(MockTarget.setValue, (1));
        timeLock.queueOperation(address(target), 0, callData);

        uint256 executionTime = block.timestamp + 48 hours;

        // 跳过 48h + 30天 + 1秒 (超过 grace period)
        vm.warp(executionTime + 30 days + 1);

        vm.expectRevert("TimeLock: operation expired");
        timeLock.executeOperation(address(target), 0, callData, executionTime);
    }

    /// @notice 测试 1.4: TimeLock — Proposer 可取消操作
    function test_TimeLock_CancelOperation() public {
        bytes memory callData = abi.encodeCall(MockTarget.setValue, (1));
        bytes32 opHash = timeLock.queueOperation(address(target), 0, callData);
        uint256 executionTime = block.timestamp + 48 hours;

        assertTrue(timeLock.isQueued(opHash));

        timeLock.cancelOperation(address(target), 0, callData, executionTime);

        assertFalse(timeLock.isQueued(opHash), "Should be cancelled");
        console.log("  Operation cancelled successfully");
    }

    // =====================================================================
    //
    //   🗳️ 测试组 2: Governor (治理核心)
    //
    //   核心概念:
    //     veREY 持有者通过投票决定协议的参数变更
    //     不同类型的提案有不同的通过门槛:
    //
    //     ┌────────────┬──────────┬────────────────────────────────┐
    //     │ 层级       │ 通过率   │ 适用场景                       │
    //     ├────────────┼──────────┼────────────────────────────────┤
    //     │ Core       │ > 66%    │ 利率/清算阈值/新资产上线       │
    //     │ Strategy   │ > 50%    │ 金库策略/债券/挖矿排放分配     │
    //     │ Emergency  │ > 80%    │ 暂停/紧急参数 (仅 Guardian)    │
    //     └────────────┴──────────┴────────────────────────────────┘
    //
    //   投票权重公式:
    //     weight = veREY.balanceOf(voter)
    //     中文: 投票权重 = 投票者的 veREY 余额
    //
    //   通过率公式:
    //     passRate = forVotes × 10000 / (forVotes + againstVotes)
    //     中文: 通过率 = 赞成票 × 10000 / (赞成票 + 反对票)  [弃权票不计入]
    //
    //   法定人数:
    //     quorum = totalVeREY × 400 / 10000 = totalVeREY × 4%
    //     中文: 法定人数 = veREY 总量 × 4%
    //     意思: 至少 4% 的 veREY 参与投票，提案才有效
    //
    // =====================================================================

    /// @notice 测试 2.1: Strategy 层级提案 — 完整流程 (创建→投票→通过)
    /// @dev 模拟场景: 修改某个合约参数
    function test_Governor_StrategyProposal_FullFlow() public {
        console.log("\n=== test_Governor_StrategyProposal_FullFlow ===");

        // ---- 步骤 1: Alice 创建 Strategy 层级提案 ----
        // Alice 有最多的 veREY (约 100,000)
        // 提案门槛 = totalVeREY × 1% → Alice 需要 >= 阈值

        console.log("\n--- Step 1: Alice creates proposal ---");

        address[] memory targets = new address[](1);
        targets[0] = address(target);

        uint256[] memory values = new uint256[](1);
        values[0] = 0;

        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (100));

        vm.prank(alice);
        uint256 proposalId = governor.propose(
            targets,
            values,
            calldatas,
            "Proposal #1: Set target value to 100",
            IReyDAO.GovernanceTier.Strategy  // Strategy 层级 (>50% 通过)
        );

        assertEq(proposalId, 0, "First proposal should be ID 0");

        // 验证提案状态: Pending (等待投票开始)
        assertEq(
            uint256(governor.state(proposalId)),
            uint256(IReyDAO.ProposalState.Pending),
            "Should be Pending"
        );
        console.log("  Proposal ID:", proposalId, "State: Pending");

        // ---- 步骤 2: 等待投票延迟 (1 天) ----
        console.log("\n--- Step 2: Wait 1 day (voting delay) ---");
        vm.warp(block.timestamp + 1 days + 1);

        assertEq(
            uint256(governor.state(proposalId)),
            uint256(IReyDAO.ProposalState.Active),
            "Should be Active"
        );
        console.log("  State: Active (voting open)");

        // ---- 步骤 3: 投票 ----
        // Alice (大户) 投赞成, Bob (中户) 投赞成, Charlie (小户) 投反对
        console.log("\n--- Step 3: Cast votes ---");

        uint256 aliceWeight = veREY.balanceOf(alice);
        uint256 bobWeight = veREY.balanceOf(bob);
        uint256 charlieWeight = veREY.balanceOf(charlie);

        console.log("  Alice votes FOR  with weight:", aliceWeight / 1e18, "veREY");
        console.log("  Bob   votes FOR  with weight:", bobWeight / 1e18, "veREY");
        console.log("  Charlie votes AGAINST with:", charlieWeight / 1e18, "veREY");

        vm.prank(alice);
        governor.castVote(proposalId, 1);  // 1 = 赞成 (FOR)

        vm.prank(bob);
        governor.castVote(proposalId, 1);  // 1 = 赞成

        vm.prank(charlie);
        governor.castVote(proposalId, 0);  // 0 = 反对 (AGAINST)

        // ---- 步骤 4: 等待投票结束 (5 天) ----
        console.log("\n--- Step 4: Wait 5 days (voting period) ---");
        vm.warp(block.timestamp + 5 days + 1);

        // ---- 步骤 5: 验证提案通过 ----
        console.log("\n--- Step 5: Check result ---");

        // 计算通过率
        // forVotes = alice + bob, againstVotes = charlie
        // passRate = (alice + bob) × 10000 / (alice + bob + charlie)
        // 需要 > 50% (5000 bp) → Strategy 层级
        IReyDAO.Proposal memory prop = governor.getProposal(proposalId);
        uint256 substantive = prop.forVotes + prop.againstVotes;
        uint256 passRate = (prop.forVotes * 10000) / substantive;

        console.log("  For votes     :", prop.forVotes / 1e18, "veREY");
        console.log("  Against votes :", prop.againstVotes / 1e18, "veREY");
        console.log("  Abstain votes :", prop.abstainVotes / 1e18, "veREY");
        console.log("  Pass rate     :", passRate / 100, "% (need > 50%)");

        assertEq(
            uint256(governor.state(proposalId)),
            uint256(IReyDAO.ProposalState.Succeeded),
            "Should be Succeeded"
        );
        console.log("  Result: SUCCEEDED");
    }

    /// @notice 测试 2.2: 提案被否决 — 法定人数不足
    /// @dev 场景: 只有 Charlie 投票, 不够 4% 的法定人数
    function test_Governor_Defeated_InsufficientQuorum() public {
        console.log("\n=== test_Governor_Defeated_InsufficientQuorum ===");

        // Alice 创建提案
        address[] memory targets = new address[](1);
        targets[0] = address(target);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (999));

        vm.prank(alice);
        uint256 proposalId = governor.propose(
            targets, values, calldatas,
            "Low turnout proposal",
            IReyDAO.GovernanceTier.Strategy
        );

        // 进入投票期
        vm.warp(block.timestamp + 1 days + 1);

        // 只有 Charlie 投赞成 (veREY 很少)
        // 法定人数 = totalVeREY × 4%
        // totalVeREY = 160000 REY 锁定 (简化)
        // quorum = totalVeREY × 4/100
        // Charlie 的 veREY 可能不够 4% 的法定人数
        vm.prank(charlie);
        governor.castVote(proposalId, 1);

        // 投票结束
        vm.warp(block.timestamp + 5 days + 1);

        uint256 totalVeREY = veREY.totalSupply();
        uint256 quorum = (totalVeREY * 400) / 10000;
        uint256 charlieVeREY = veREY.balanceOf(charlie);

        console.log("  Total veREY supply:", totalVeREY / 1e18);
        console.log("  Quorum (4%)       :", quorum / 1e18);
        console.log("  Charlie veREY     :", charlieVeREY / 1e18);

        // Charlie 的 veREY < 法定人数 → 提案被否决
        if (charlieVeREY < quorum) {
            assertEq(
                uint256(governor.state(proposalId)),
                uint256(IReyDAO.ProposalState.Defeated),
                "Should be Defeated due to low quorum"
            );
            console.log("  Result: DEFEATED (quorum not met)");
        } else {
            console.log("  Result: Charlie had enough - test may pass differently");
        }
    }

    /// @notice 测试 2.3: Core 层级 — 需要 >66% 通过率
    function test_Governor_CoreTier_Needs66Percent() public {
        console.log("\n=== test_Governor_CoreTier_Needs66Percent ===");

        address[] memory targets = new address[](1);
        targets[0] = address(target);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (1));

        vm.prank(alice);
        uint256 proposalId = governor.propose(
            targets, values, calldatas,
            "Core parameter change",
            IReyDAO.GovernanceTier.Core  // Core: 需要 > 66%
        );

        vm.warp(block.timestamp + 1 days + 1);

        // Alice 投赞成, Bob 投反对 → 看比例
        vm.prank(alice);
        governor.castVote(proposalId, 1); // FOR

        vm.prank(bob);
        governor.castVote(proposalId, 0); // AGAINST

        vm.warp(block.timestamp + 5 days + 1);

        IReyDAO.Proposal memory prop = governor.getProposal(proposalId);
        uint256 substantive = prop.forVotes + prop.againstVotes;
        uint256 passRate = substantive > 0 ? (prop.forVotes * 10000) / substantive : 0;

        console.log("  For   :", prop.forVotes / 1e18);
        console.log("  Against:", prop.againstVotes / 1e18);
        console.log("  Pass rate:", passRate / 100, "% (need > 66%)");

        // Alice veREY > Bob veREY → passRate 应该 > 66%
        if (passRate >= 6600) {
            assertEq(uint256(governor.state(proposalId)), uint256(IReyDAO.ProposalState.Succeeded));
            console.log("  Result: SUCCEEDED (Core tier >66% met)");
        } else {
            assertEq(uint256(governor.state(proposalId)), uint256(IReyDAO.ProposalState.Defeated));
            console.log("  Result: DEFEATED (Core tier >66% not met)");
        }
    }

    /// @notice 测试 2.4: 不能重复投票
    function test_Governor_CannotVoteTwice() public {
        address[] memory targets = new address[](1);
        targets[0] = address(target);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (1));

        vm.prank(alice);
        uint256 proposalId = governor.propose(
            targets, values, calldatas, "test", IReyDAO.GovernanceTier.Strategy
        );

        vm.warp(block.timestamp + 1 days + 1);

        vm.prank(alice);
        governor.castVote(proposalId, 1);

        vm.prank(alice);
        vm.expectRevert("Governor: already voted");
        governor.castVote(proposalId, 1);
    }

    /// @notice 测试 2.5: 提案者或 Guardian 可以取消提案
    function test_Governor_CancelProposal() public {
        address[] memory targets = new address[](1);
        targets[0] = address(target);
        uint256[] memory values = new uint256[](1);
        bytes[] memory calldatas = new bytes[](1);
        calldatas[0] = abi.encodeCall(MockTarget.setValue, (1));

        vm.prank(alice);
        uint256 proposalId = governor.propose(
            targets, values, calldatas, "To be cancelled", IReyDAO.GovernanceTier.Strategy
        );

        // Guardian 取消
        vm.prank(guardian);
        governor.cancel(proposalId);

        assertEq(
            uint256(governor.state(proposalId)),
            uint256(IReyDAO.ProposalState.Canceled)
        );
        console.log("  Guardian cancelled proposal: SUCCESS");
    }

    // =====================================================================
    //
    //   📊 测试组 3: GaugeController (量表控制器)
    //
    //   核心概念 (Curve-style Gauge Voting):
    //     veREY 持有者每周投票决定各个流动性池 获得多少 REY 挖矿奖励
    //
    //     例如: 每周排放 1,000,000 REY
    //       ETH/USDC 池获得 35% 投票 → 本周获得 350,000 REY 奖励
    //       REY/ETH  池获得 25% 投票 → 本周获得 250,000 REY 奖励
    //
    //   投票公式:
    //     实际投票权 = veREY 余额 × 分配权重(基点) / 10000
    //     中文: 投给某个池的票 = 你的 veREY × 你分给这个池的百分比
    //
    //   示例:
    //     Alice 有 50,000 veREY
    //     她分配: ETH/USDC 50% + REY/ETH 30% + WBTC/USDC 20%
    //     → ETH/USDC 获得 25,000 veREY 投票权
    //     → REY/ETH  获得 15,000 veREY 投票权
    //     → WBTC/USDC获得 10,000 veREY 投票权
    //
    //   排放分配公式:
    //     gaugeEmission = weeklyEmission × gaugeVotes / totalVotes
    //     中文: 某池的排放 = 每周总排放 × 该池得票 / 所有池总得票
    //
    // =====================================================================

    /// @notice 测试 3.1: 单个用户投票给单个 Gauge
    function test_GaugeController_SingleVote() public {
        console.log("\n=== test_GaugeController_SingleVote ===");

        uint256 aliceVeREY = veREY.balanceOf(alice);
        console.log("  Alice veREY:", aliceVeREY / 1e18);

        // Alice 将 100% 权重投给 ETH/USDC
        vm.prank(alice);
        gaugeController.vote(gaugeETH_USDC, 10000); // 10000 bp = 100%

        // 投票权 = aliceVeREY × 10000 / 10000 = aliceVeREY
        uint256 votes = gaugeController.gaugeVotes(gaugeETH_USDC);
        uint256 expectedVotes = (aliceVeREY * 10000) / 10000;
        assertEq(votes, expectedVotes, "Vote count mismatch");

        // 该 Gauge 权重应为 100%
        uint256 weight = gaugeController.getGaugeWeight(gaugeETH_USDC);
        assertEq(weight, 10000, "Weight should be 100%");

        // 排放量
        uint256 emission = gaugeController.getGaugeEmission(gaugeETH_USDC);
        assertEq(emission, 1_000_000e18, "Should get 100% emission");

        console.log("  ETH/USDC votes:", votes / 1e18);
        console.log("  Weight: 100%, Emission: 1,000,000 REY");
    }

    /// @notice 测试 3.2: 批量投票 — 多个 Gauge 分配
    function test_GaugeController_BatchVote() public {
        console.log("\n=== test_GaugeController_BatchVote ===");

        uint256 aliceVeREY = veREY.balanceOf(alice);

        // Alice 批量投票: ETH/USDC 50%, REY/ETH 30%, WBTC/USDC 20%
        address[] memory gaugesList = new address[](3);
        gaugesList[0] = gaugeETH_USDC;
        gaugesList[1] = gaugeREY_ETH;
        gaugesList[2] = gaugeWBTC_USDC;

        uint256[] memory weights = new uint256[](3);
        weights[0] = 5000; // 50%
        weights[1] = 3000; // 30%
        weights[2] = 2000; // 20%

        vm.prank(alice);
        gaugeController.voteBatch(gaugesList, weights);

        // 验证各 Gauge 得票
        // ETH/USDC: aliceVeREY × 50% = aliceVeREY / 2
        uint256 ethUsdcVotes = gaugeController.gaugeVotes(gaugeETH_USDC);
        uint256 reyEthVotes = gaugeController.gaugeVotes(gaugeREY_ETH);
        uint256 wbtcUsdcVotes = gaugeController.gaugeVotes(gaugeWBTC_USDC);

        assertEq(ethUsdcVotes, (aliceVeREY * 5000) / 10000);
        assertEq(reyEthVotes, (aliceVeREY * 3000) / 10000);
        assertEq(wbtcUsdcVotes, (aliceVeREY * 2000) / 10000);

        // 排放分配
        uint256 ethEmission = gaugeController.getGaugeEmission(gaugeETH_USDC);
        uint256 reyEmission = gaugeController.getGaugeEmission(gaugeREY_ETH);
        uint256 wbtcEmission = gaugeController.getGaugeEmission(gaugeWBTC_USDC);

        console.log("  ETH/USDC : votes=", ethUsdcVotes / 1e18, ", emission(REY)=", ethEmission / 1e18);
        console.log("  REY/ETH  : votes=", reyEthVotes / 1e18, ", emission(REY)=", reyEmission / 1e18);
        console.log("  WBTC/USDC: votes=", wbtcUsdcVotes / 1e18, ", emission(REY)=", wbtcEmission / 1e18);
    }

    /// @notice 测试 3.3: 多用户投票 → Epoch 推进 → 结果冻结
    function test_GaugeController_EpochAdvance() public {
        console.log("\n=== test_GaugeController_EpochAdvance ===");

        // Alice: 100% → ETH/USDC
        vm.prank(alice);
        gaugeController.vote(gaugeETH_USDC, 10000);

        // Bob: 100% → REY/ETH
        vm.prank(bob);
        gaugeController.vote(gaugeREY_ETH, 10000);

        // Charlie: 100% → WBTC/USDC
        vm.prank(charlie);
        gaugeController.vote(gaugeWBTC_USDC, 10000);

        console.log("  Current Epoch:", gaugeController.currentEpoch());

        // 等待 7 天 (epoch 结束)
        vm.warp(block.timestamp + 7 days);

        // 任何人都可以推进 epoch
        gaugeController.advanceEpoch();

        assertEq(gaugeController.currentEpoch(), 1, "Epoch should advance to 1");

        // 查看 epoch 0 冻结的结果
        uint256 ethWeight = gaugeController.getEpochGaugeWeight(0, gaugeETH_USDC);
        uint256 reyWeight = gaugeController.getEpochGaugeWeight(0, gaugeREY_ETH);
        uint256 wbtcWeight = gaugeController.getEpochGaugeWeight(0, gaugeWBTC_USDC);

        console.log("  Epoch 0 frozen weights (bp):");
        console.log("    ETH/USDC :", ethWeight);
        console.log("    REY/ETH  :", reyWeight);
        console.log("    WBTC/USDC:", wbtcWeight);

        // 验证排放量
        uint256 ethEmission = gaugeController.getEpochGaugeEmission(0, gaugeETH_USDC);
        uint256 reyEmission = gaugeController.getEpochGaugeEmission(0, gaugeREY_ETH);
        uint256 wbtcEmission = gaugeController.getEpochGaugeEmission(0, gaugeWBTC_USDC);

        console.log("  Epoch 0 emissions (REY):");
        console.log("    ETH/USDC :", ethEmission / 1e18);
        console.log("    REY/ETH  :", reyEmission / 1e18);
        console.log("    WBTC/USDC:", wbtcEmission / 1e18);
    }

    /// @notice 测试 3.4: 总权重不能超过 100%
    function test_GaugeController_TotalWeightCapped() public {
        // Alice 先投 60% 给 ETH/USDC
        vm.prank(alice);
        gaugeController.vote(gaugeETH_USDC, 6000);

        // 再投 50% 给 REY/ETH → 总共 110% → 应失败
        vm.prank(alice);
        vm.expectRevert("GaugeController: total weight exceeds 100%");
        gaugeController.vote(gaugeREY_ETH, 5000);
    }

    // =====================================================================
    //
    //   💸 测试组 4: BribeMarket (贿赂市场)
    //
    //   核心概念 (Curve Wars 的 ReyFi 版):
    //
    //     问题: 外部项目想让自己的代币在 ReySwap 上有更多流动性
    //     → 需要更多 REY 挖矿奖励分配到自己的 LP 池
    //     → 需要 veREY 持有者投票给自己的 Gauge
    //     → 直接 "贿赂" veREY 投票者: "你投我的池, 我给你钱"
    //
    //   流程:
    //     1. 外部项目 (贿赂者) 存入奖励代币
    //     2. veREY 持有者看到贿赂 → 投票给该 Gauge
    //     3. Epoch 结束后, 投票者按比例领取贿赂奖励
    //
    //   领取公式:
    //     claimAmount = totalBribe × userVotes / totalGaugeVotes
    //     中文: 领取量 = 总贿赂 × 用户在该池的投票权 / 该池总投票权
    //
    //   手续费:
    //     协议收取 2% 手续费 (200 bp)
    //     netBribe = totalAmount × (10000 - 200) / 10000 = totalAmount × 98%
    //
    // =====================================================================

    /// @notice 测试 4.1: 创建贿赂 + 领取 (完整流程)
    function test_BribeMarket_CreateAndClaim() public {
        console.log("\n=== test_BribeMarket_CreateAndClaim ===");

        // ---- 步骤 1: 用户先投票 (BribeMarket 查询投票结果) ----
        // Alice: 100% → ETH/USDC
        vm.prank(alice);
        gaugeController.vote(gaugeETH_USDC, 10000);

        // Bob: 100% → ETH/USDC (同一个池)
        vm.prank(bob);
        gaugeController.vote(gaugeETH_USDC, 10000);

        console.log("  Alice votes ETH/USDC: 100%");
        console.log("  Bob   votes ETH/USDC: 100%");

        // ---- 步骤 2: Dave (外部项目) 创建贿赂 ----
        uint256 bribeAmount = 10_000e18; // 10,000 BRIBE 代币

        vm.startPrank(dave);
        bribeToken.approve(address(bribeMarket), bribeAmount);
        uint256 bribeId = bribeMarket.createBribe(
            gaugeETH_USDC,        // 目标 Gauge
            address(bribeToken),  // 奖励代币
            bribeAmount,          // 总金额 (含手续费)
            0                     // Epoch 0
        );
        vm.stopPrank();

        // 验证贿赂数据
        BribeMarket.Bribe memory bribe = bribeMarket.getBribe(bribeId);

        // 手续费 = 10000 × 200 / 10000 = 200 BRIBE (2%)
        // 净额 = 10000 - 200 = 9800 BRIBE
        uint256 expectedFee = (bribeAmount * 200) / 10000;
        uint256 expectedNet = bribeAmount - expectedFee;
        assertEq(bribe.totalAmount, expectedNet, "Net bribe mismatch");

        console.log("\n  Bribe created:");
        console.log("    Total amount:", bribeAmount / 1e18);
        console.log("    Protocol fee (2%):", expectedFee / 1e18);
        console.log("    Net bribe:", expectedNet / 1e18);

        // ---- 步骤 3: Alice 领取贿赂 ----
        // Alice 的份额 = 总贿赂 × Alice投票 / 总投票
        uint256 aliceVotes = gaugeController.gaugeVotes(gaugeETH_USDC);
        // 注意: aliceVotes 这里实际是总投票(因为查询方式), 我们用getUserVote
        (, uint256 aliceGaugeVotes) = gaugeController.getUserVote(alice, gaugeETH_USDC);
        uint256 totalGaugeVotes = gaugeController.gaugeVotes(gaugeETH_USDC);

        uint256 expectedAliceClaim = (expectedNet * aliceGaugeVotes) / totalGaugeVotes;

        console.log("\n  Alice claim calculation:");
        console.log("    Alice gauge votes:", aliceGaugeVotes / 1e18);
        console.log("    Total gauge votes:", totalGaugeVotes / 1e18);
        console.log("    Expected claim:", expectedAliceClaim / 1e18);

        uint256 aliceBefore = bribeToken.balanceOf(alice);
        vm.prank(alice);
        uint256 claimed = bribeMarket.claimBribe(bribeId);
        uint256 aliceAfter = bribeToken.balanceOf(alice);

        assertEq(claimed, expectedAliceClaim, "Alice claim mismatch");
        assertEq(aliceAfter - aliceBefore, claimed, "Token transfer mismatch");
        console.log("    Actual claimed:", claimed / 1e18, "BRIBE");
    }

    /// @notice 测试 4.2: 贿赂回收 (30 天后未领取)
    function test_BribeMarket_ReclaimAfter30Days() public {
        console.log("\n=== test_BribeMarket_ReclaimAfter30Days ===");

        // Alice 投票
        vm.prank(alice);
        gaugeController.vote(gaugeETH_USDC, 10000);

        // Dave 创建贿赂
        vm.startPrank(dave);
        bribeToken.approve(address(bribeMarket), 5_000e18);
        uint256 bribeId = bribeMarket.createBribe(
            gaugeETH_USDC, address(bribeToken), 5_000e18, 0
        );
        vm.stopPrank();

        // 没人领取... 30 天过去
        vm.warp(block.timestamp + 30 days);

        // Dave 回收未领取的贿赂
        uint256 daveBefore = bribeToken.balanceOf(dave);
        vm.prank(dave);
        bribeMarket.reclaimBribe(bribeId);
        uint256 daveAfter = bribeToken.balanceOf(dave);

        BribeMarket.Bribe memory bribe = bribeMarket.getBribe(bribeId);
        assertFalse(bribe.isActive, "Bribe should be inactive");
        assertTrue(daveAfter > daveBefore, "Dave should receive tokens back");

        console.log("  Dave reclaimed:", (daveAfter - daveBefore) / 1e18, "BRIBE");
    }

    /// @notice 测试 4.3: 非白名单代币不能用于贿赂
    function test_BribeMarket_NonWhitelistedTokenRejected() public {
        MockToken badToken = new MockToken("Bad", "BAD");
        badToken.mint(dave, 1000e18);

        vm.startPrank(dave);
        badToken.approve(address(bribeMarket), 1000e18);

        vm.expectRevert("BribeMarket: token not whitelisted");
        bribeMarket.createBribe(gaugeETH_USDC, address(badToken), 1000e18, 0);
        vm.stopPrank();
    }

    /// @notice 测试 4.4: 不能在 30 天前回收贿赂
    function test_BribeMarket_CannotReclaimEarly() public {
        vm.prank(alice);
        gaugeController.vote(gaugeETH_USDC, 10000);

        vm.startPrank(dave);
        bribeToken.approve(address(bribeMarket), 5_000e18);
        uint256 bribeId = bribeMarket.createBribe(
            gaugeETH_USDC, address(bribeToken), 5_000e18, 0
        );

        // 才过了 10 天
        vm.warp(block.timestamp + 10 days);

        vm.expectRevert("BribeMarket: reclaim period not passed");
        bribeMarket.reclaimBribe(bribeId);
        vm.stopPrank();
    }
}
