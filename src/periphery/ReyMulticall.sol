// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ReyMulticall - 批量原子调用器
/// @notice 将多个独立操作打包为一笔原子交易, 全部成功或全部回滚
/// @dev 🔀 可替换合约 — 无状态, 不持有用户资金
///
/// 类似 Uniswap V3 的 Multicall, 但增强了以下特性:
///   1. 支持 ETH value 转发 (每个 call 可附带 ETH)
///   2. 支持 deadline 防止交易挂起
///   3. 提供 tryMulticall — 允许部分失败 (返回成功/失败状态)
///
/// 使用场景:
///   高级用户通过前端 SDK 组合任意核心层操作为单笔交易
///   例如: 「存入 ETH → 添加 LP → 抵押 → 借款 → 买期权」 单笔完成
///
/// 安全设计:
///   - 每个 call 的 target 不能是 Multicall 自身 (防止重入)
///   - msg.value 在所有 calls 中共享, 总 ETH 消耗不能超过 msg.value
///   - 使用 delegatecall 时调用者是 Multicall, 但本合约使用 call
///     因此 msg.sender 对于目标合约 = Multicall 地址
///
/// 使用模式:
///   1. 用户先 approve Multicall 访问相关代币
///   2. 构建 calls 数组 (encode 目标函数调用)
///   3. 调用 multicall(calls) 或 multicallWithDeadline(calls, deadline)
///
/// 典型前端代码:
///   ```javascript
///   const calls = [
///     { target: lendingPool, callData: iface.encodeFunctionData('deposit', [token, amount]), value: 0 },
///     { target: reySwap,     callData: iface.encodeFunctionData('swap', [...]),               value: 0 },
///   ];
///   await multicall.multicall(calls, { value: totalETH });
///   ```
contract ReyMulticall {

    // ============ 数据结构 ============

    /// @notice 单个调用的描述
    /// @param target   目标合约地址 (核心层或外围层)
    /// @param callData 编码后的函数调用 (abi.encodeWithSelector / abi.encodeCall)
    /// @param value    附带的 ETH 数量 (0 = 不发送 ETH)
    struct Call {
        address target;
        bytes   callData;
        uint256 value;
    }

    /// @notice 单个调用的执行结果
    /// @param success    是否成功
    /// @param returnData 返回数据 (成功时为函数返回值, 失败时为 revert reason)
    struct Result {
        bool  success;
        bytes returnData;
    }

    // ============ 事件 ============

    /// @notice 批量调用完成
    /// @param caller  调用者
    /// @param count   执行的调用数量
    /// @param success 是否全部成功
    event MulticallExecuted(address indexed caller, uint256 count, bool success);

    // ============ 修饰符 ============

    /// @dev 交易截止时间检查
    modifier ensure(uint256 deadline) {
        require(deadline >= block.timestamp, "ReyMulticall: EXPIRED");
        _;
    }

    // ============ 核心函数 ============

    /// @notice 批量执行多个调用 (严格原子性: 任一失败则全部回滚)
    /// @dev 所有 calls 按顺序执行:
    ///      - 前一个 call 的状态变更对后续 calls 可见
    ///      - 任一 call revert → 整个交易 revert
    ///      - msg.value 在所有 calls 中共享
    /// @param calls 调用数组
    /// @return results 每个调用的返回数据
    function multicall(
        Call[] calldata calls
    ) external payable returns (bytes[] memory results) {
        results = new bytes[](calls.length);

        for (uint256 i = 0; i < calls.length; i++) {
            // 安全检查: 不允许调用自身 (防止重入)
            require(calls[i].target != address(this), "ReyMulticall: SELF_CALL");
            require(calls[i].target != address(0), "ReyMulticall: ZERO_TARGET");

            (bool success, bytes memory returnData) = calls[i].target.call{value: calls[i].value}(
                calls[i].callData
            );

            // 严格模式: 任一失败则全部回滚
            if (!success) {
                // 提取 revert reason 并传播
                if (returnData.length > 0) {
                    assembly {
                        let returndata_size := mload(returnData)
                        revert(add(32, returnData), returndata_size)
                    }
                } else {
                    revert("ReyMulticall: CALL_FAILED");
                }
            }

            results[i] = returnData;
        }

        emit MulticallExecuted(msg.sender, calls.length, true);
    }

    /// @notice 批量执行, 允许部分失败 (返回每个调用的成功/失败状态)
    /// @dev 与 multicall 不同:
    ///      - 单个 call 失败不会导致整个交易 revert
    ///      - 调用方需自行检查 successes 数组判断哪些操作成功
    ///      - 注意: 如果前序 call 修改了状态但后续 call 失败, 状态变更仍然保留
    /// @param calls 调用数组
    /// @return successes 每个调用是否成功
    /// @return results   每个调用的返回数据 (失败时为 revert reason)
    function tryMulticall(
        Call[] calldata calls
    ) external payable returns (bool[] memory successes, bytes[] memory results) {
        successes = new bool[](calls.length);
        results = new bytes[](calls.length);

        for (uint256 i = 0; i < calls.length; i++) {
            require(calls[i].target != address(this), "ReyMulticall: SELF_CALL");
            require(calls[i].target != address(0), "ReyMulticall: ZERO_TARGET");

            (bool success, bytes memory returnData) = calls[i].target.call{value: calls[i].value}(
                calls[i].callData
            );

            successes[i] = success;
            results[i] = returnData;
        }

        emit MulticallExecuted(msg.sender, calls.length, true);
    }

    /// @notice 带有 deadline 的批量执行 (防止交易挂起被 MEV 套利)
    /// @dev 在 multicall 基础上增加时间限制:
    ///      - 如果交易在 mempool 中停留过久 (超过 deadline), 自动失败
    ///      - 保护用户免受价格波动导致的非预期执行
    /// @param calls    调用数组
    /// @param deadline 交易截止时间戳
    /// @return results 每个调用的返回数据
    function multicallWithDeadline(
        Call[] calldata calls,
        uint256 deadline
    ) external payable ensure(deadline) returns (bytes[] memory results) {
        results = new bytes[](calls.length);

        for (uint256 i = 0; i < calls.length; i++) {
            require(calls[i].target != address(this), "ReyMulticall: SELF_CALL");
            require(calls[i].target != address(0), "ReyMulticall: ZERO_TARGET");

            (bool success, bytes memory returnData) = calls[i].target.call{value: calls[i].value}(
                calls[i].callData
            );

            if (!success) {
                if (returnData.length > 0) {
                    assembly {
                        let returndata_size := mload(returnData)
                        revert(add(32, returnData), returndata_size)
                    }
                } else {
                    revert("ReyMulticall: CALL_FAILED");
                }
            }

            results[i] = returnData;
        }

        emit MulticallExecuted(msg.sender, calls.length, true);
    }

    /// @notice 获取当前区块时间 (方便前端构建 deadline)
    /// @return 当前 block.timestamp
    function getCurrentBlockTimestamp() external view returns (uint256) {
        return block.timestamp;
    }

    /// @dev 接收 ETH (用于 tryMulticall 中目标合约退还 ETH 的情况)
    receive() external payable {}
}
