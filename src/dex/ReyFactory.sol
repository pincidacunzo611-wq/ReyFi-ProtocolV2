// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../interfaces/IReyFactory.sol";
import "./ReyPair.sol";

/// @title ReyFactory - 交易对工厂
/// @notice CREATE2 确定性部署交易对，管理协议手续费接收地址
/// @dev 🔒 不可变合约 — create2 确定性部署，改动会破坏地址预测
contract ReyFactory is IReyFactory {
    // ============ 状态变量 ============

    /// @notice 协议手续费接收地址 (FeeCollector)
    address public override feeTo;

    /// @notice 有权修改 feeTo 的地址
    address public override feeToSetter;

    /// @notice tokenA → tokenB → pair 地址映射
    mapping(address => mapping(address => address)) public override getPair;

    /// @notice 所有交易对地址列表
    address[] public override allPairs;

    // ============ 构造函数 ============

    /// @param _feeToSetter 有权设置 feeTo 的地址
    constructor(address _feeToSetter) {
        require(_feeToSetter != address(0), "ReyFactory: ZERO_ADDRESS");
        feeToSetter = _feeToSetter;
    }

    // ============ 查询 ============

    /// @inheritdoc IReyFactory
    function allPairsLength() external view override returns (uint256) {
        return allPairs.length;
    }

    // ============ 创建交易对 ============

    /// @notice 创建新的交易对
    /// @dev 使用 CREATE2 实现确定性地址
    /// @param tokenA 代币A地址
    /// @param tokenB 代币B地址
    /// @return pair 新创建的交易对地址
    function createPair(address tokenA, address tokenB) external override returns (address pair) {
        require(tokenA != tokenB, "ReyFactory: IDENTICAL_ADDRESSES");
        // 按地址大小排序，确保 token0 < token1
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        require(token0 != address(0), "ReyFactory: ZERO_ADDRESS");
        require(getPair[token0][token1] == address(0), "ReyFactory: PAIR_EXISTS");

        // CREATE2 部署 — salt 基于 token0 和 token1
        bytes memory bytecode = type(ReyPair).creationCode;
        bytes32 salt = keccak256(abi.encodePacked(token0, token1));
        assembly {
            pair := create2(0, add(bytecode, 32), mload(bytecode), salt)
        }
        require(pair != address(0), "ReyFactory: CREATE2_FAILED");

        // 初始化交易对
        ReyPair(pair).initialize(token0, token1);

        // 双向映射
        getPair[token0][token1] = pair;
        getPair[token1][token0] = pair;
        allPairs.push(pair);

        emit PairCreated(token0, token1, pair, allPairs.length);
    }

    // ============ 管理操作 ============

    /// @notice 设置协议手续费接收地址
    /// @param _feeTo 新的手续费接收地址 (通常为 FeeCollector)
    function setFeeTo(address _feeTo) external override {
        require(msg.sender == feeToSetter, "ReyFactory: FORBIDDEN");
        feeTo = _feeTo;
    }

    /// @notice 转移 feeTo 设置权
    function setFeeToSetter(address _feeToSetter) external override {
        require(msg.sender == feeToSetter, "ReyFactory: FORBIDDEN");
        require(_feeToSetter != address(0), "ReyFactory: ZERO_ADDRESS");
        feeToSetter = _feeToSetter;
    }
}
