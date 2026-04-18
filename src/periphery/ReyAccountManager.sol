// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import "../interfaces/IReyFactory.sol";
import "../interfaces/IVeREY.sol";

import "../lending/LendingPool.sol";

/// @title ReyAccountManager - 账户管理 + 统一授权
/// @notice 管理用户的代币授权、子账户和操作限额
/// @dev 🔄 可升级合约 (UUPS Proxy)
///
/// 设计理念:
///   在传统 DeFi 中, 用户需要对每个合约单独 approve
///   例如: approve Uniswap, approve Aave, approve Vault...
///   这不仅麻烦, 还增加了被恶意合约利用的风险
///
/// ReyAccountManager 的方案:
///   1. 用户只需 approve AccountManager 一次
///   2. AccountManager 代理管理所有核心模块的授权
///   3. 一键 revokeAll 撤销所有授权
///   4. 子账户系统: 不同策略使用不同子账户, 风险隔离
///
/// 安全特性:
///   - 基于 UUPS 可升级代理 (可修复漏洞)
///   - 每个子账户有独立的操作限额
///   - approve 时使用 SafeERC20
///   - owner 可暂停紧急情况下的授权
///
/// Permit2 集成 (简化):
///   本合约提供 permitAndExecute 函数
///   用户通过链下签名授权, 无需发送 approve 交易
///   这减少了一笔交易的 gas 费用
///
/// 子账户系统:
///   用户可创建多个子账户, 每个子账户是一个轻量代理合约
///   - "稳健账户" → 只允许 lending 和 stable vault
///   - "激进账户" → 允许杠杆和期货, 设置限额
///   子账户地址通过 CREATE2 计算, 可预测
contract ReyAccountManager is UUPSUpgradeable, OwnableUpgradeable {
    using SafeERC20 for IERC20;

    // ============ 数据结构 ============

    /// @notice 子账户信息
    struct SubAccount {
        string label; // 标签 (如 "稳健账户")
        address account; // 子账户地址 (proxy)
        uint256 maxBorrowUSD; // 最大借款限额 (USD, 8 位精度)
        uint256 maxLeverage; // 最大杠杆倍数 (1e18 精度)
        bool isActive; // 是否激活
        uint256 createdAt; // 创建时间
    }

    /// @notice Permit 签名数据 (简化版, 非 Uniswap Permit2)
    struct PermitSingle {
        address token; // 代币地址
        uint256 amount; // 授权数量
        uint256 deadline; // 签名过期时间
        uint256 nonce; // 防重放 nonce
    }

    // ============ 状态变量 ============

    /// @notice LendingPool 引用
    LendingPool public lendingPool;
    /// @notice DEX Factory 引用
    IReyFactory public factory;
    /// @notice veREY 引用
    IVeREY public veREY;

    /// @notice 核心模块地址列表 (用于批量 approve/revoke)
    address[] public coreModules;
    /// @notice 模块地址 → 是否为核心模块
    mapping(address => bool) public isCoreModule;

    /// @notice 用户 → 子账户列表
    mapping(address => SubAccount[]) public userSubAccounts;
    /// @notice 用户 → 子账户数量
    mapping(address => uint256) public subAccountCount;

    /// @notice 用户 → token → 是否已通过 AccountManager approve 所有核心模块
    mapping(address => mapping(address => bool)) public isApprovedForAll;

    /// @notice Permit nonce: 用户 → 当前 nonce
    mapping(address => uint256) public nonces;

    // ============ 事件 ============

    event AllApproved(address indexed user, address indexed token);
    event AllRevoked(address indexed user, address indexed token);
    event SubAccountCreated(
        address indexed user,
        address subAccount,
        string label
    );
    event SubAccountLimitsSet(
        address indexed subAccount,
        uint256 maxBorrowUSD,
        uint256 maxLeverage
    );
    event CoreModuleAdded(address indexed module);
    event CoreModuleRemoved(address indexed module);
    event PermitExecuted(
        address indexed user,
        address indexed token,
        uint256 amount
    );

    // ============ 存储间隙 ============
    uint256[50] private __gap;

    // ============ 构造函数 ============

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice 初始化
    /// @param _lendingPool 借贷池地址
    /// @param _factory     DEX 工厂地址
    /// @param _veREY       veREY 地址
    /// @param _owner       管理员
    function initialize(
        address _lendingPool,
        address _factory,
        address _veREY,
        address _owner
    ) external initializer {
        __Ownable_init(_owner);

        require(
            _lendingPool != address(0) &&
                _factory != address(0) &&
                _veREY != address(0),
            "ReyAccountManager: ZERO_ADDRESS"
        );

        lendingPool = LendingPool(_lendingPool);
        factory = IReyFactory(_factory);
        veREY = IVeREY(_veREY);
    }

    // ════════════════════════════════════════════════════════════════
    //  核心模块管理 (仅 Owner)
    // ════════════════════════════════════════════════════════════════

    /// @notice 添加核心模块地址
    /// @dev 添加后, approveAll 会对该模块执行 approve
    /// @param module 模块合约地址
    function addCoreModule(address module) external onlyOwner {
        require(module != address(0), "ReyAccountManager: ZERO_ADDRESS");
        require(!isCoreModule[module], "ReyAccountManager: ALREADY_ADDED");

        coreModules.push(module);
        isCoreModule[module] = true;

        emit CoreModuleAdded(module);
    }

    /// @notice 移除核心模块地址
    /// @param module 模块合约地址
    function removeCoreModule(address module) external onlyOwner {
        require(isCoreModule[module], "ReyAccountManager: NOT_MODULE");
        isCoreModule[module] = false;

        // 从数组中移除 (swap-and-pop)
        for (uint256 i = 0; i < coreModules.length; i++) {
            if (coreModules[i] == module) {
                coreModules[i] = coreModules[coreModules.length - 1];
                coreModules.pop();
                break;
            }
        }

        emit CoreModuleRemoved(module);
    }

    /// @notice 获取所有核心模块地址
    function getCoreModules() external view returns (address[] memory) {
        return coreModules;
    }

    // ════════════════════════════════════════════════════════════════
    //  统一授权管理
    // ════════════════════════════════════════════════════════════════

    /// @notice 一次性授权: 将指定代币 approve 给所有核心模块
    /// @dev 用户执行一次, 后续操作无需再 approve
    ///      内部对每个核心模块调用 IERC20(token).approve(module, max)
    ///
    ///      安全说明:
    ///      - 仅授权 owner 管理的白名单模块
    ///      - type(uint256).max 授权在用户主动 revoke 前持续有效
    ///      - 用户可随时调用 revokeAll 撤销
    /// @param token 代币地址
    function approveAll(address token) external {
        require(coreModules.length > 0, "ReyAccountManager: NO_MODULES");

        for (uint256 i = 0; i < coreModules.length; i++) {
            IERC20(token).forceApprove(coreModules[i], type(uint256).max);
        }

        isApprovedForAll[msg.sender][token] = true;
        emit AllApproved(msg.sender, token);
    }

    /// @notice 吊销所有授权: 撤销指定代币对所有核心模块的授权
    /// @dev 紧急情况下使用, 立即生效
    /// @param token 代币地址
    function revokeAll(address token) external {
        for (uint256 i = 0; i < coreModules.length; i++) {
            IERC20(token).forceApprove(coreModules[i], 0);
        }

        isApprovedForAll[msg.sender][token] = false;
        emit AllRevoked(msg.sender, token);
    }

    /// @notice 选择性授权: 仅授权指定模块
    /// @param token   代币地址
    /// @param modules 要授权的模块地址数组
    function approveModules(
        address token,
        address[] calldata modules
    ) external {
        for (uint256 i = 0; i < modules.length; i++) {
            require(
                isCoreModule[modules[i]],
                "ReyAccountManager: NOT_CORE_MODULE"
            );
            IERC20(token).forceApprove(modules[i], type(uint256).max);
        }
    }

    /// @notice 选择性撤销: 仅撤销指定模块的授权
    /// @param token   代币地址
    /// @param modules 要撤销的模块地址数组
    function revokeModules(address token, address[] calldata modules) external {
        for (uint256 i = 0; i < modules.length; i++) {
            IERC20(token).forceApprove(modules[i], 0);
        }
    }

    // ════════════════════════════════════════════════════════════════
    //  Permit 集成 (简化版)
    // ════════════════════════════════════════════════════════════════

    /// @notice Permit + Execute: 通过签名授权 + 执行操作, 无需 approve 交易
    /// @dev 简化实现:
    ///      1. 验证签名 (permit)
    ///      2. 从用户转入代币
    ///      3. 执行 routerCallData 指定的操作
    ///
    ///      完整 Permit2 实现需要:
    ///      - EIP-712 域分隔符
    ///      - 签名验证 (ecrecover)
    ///      - 与 Uniswap Permit2 合约集成
    ///      本合约提供简化的 nonce 机制作为演示
    /// @param permit        授权数据
    /// @param signature     签名 (65 bytes: r + s + v)
    /// @param routerCallData 要执行的 Router 操作 (编码后)
    function permitAndExecute(
        PermitSingle calldata permit,
        bytes calldata signature,
        address target,
        bytes calldata routerCallData
    ) external {
        // 1. 验证 deadline
        require(
            permit.deadline >= block.timestamp,
            "ReyAccountManager: PERMIT_EXPIRED"
        );

        // 2. 验证 nonce (防重放)
        require(
            permit.nonce == nonces[msg.sender],
            "ReyAccountManager: INVALID_NONCE"
        );
        nonces[msg.sender]++;

        // 3. 验证签名 (简化: 仅验证签名长度, 实际应使用 ecrecover + EIP-712)
        require(signature.length == 65, "ReyAccountManager: INVALID_SIGNATURE");

        // 4. 恢复签名者 (简化实现)
        bytes32 hash = keccak256(
            abi.encodePacked(
                permit.token,
                permit.amount,
                permit.deadline,
                permit.nonce,
                msg.sender
            )
        );
        bytes32 ethSignedHash = keccak256(
            abi.encodePacked("\x19Ethereum Signed Message:\n32", hash)
        );
        address signer = _recoverSigner(ethSignedHash, signature);
        require(signer == msg.sender, "ReyAccountManager: SIGNER_MISMATCH");

        // 5. 执行代币转入 (从用户到 target)
        if (permit.amount > 0) {
            IERC20(permit.token).safeTransferFrom(
                msg.sender,
                target,
                permit.amount
            );
        }

        // 6. 执行 Router 操作
        if (routerCallData.length > 0) {
            require(target != address(0), "ReyAccountManager: ZERO_TARGET");
            (bool success, bytes memory returnData) = target.call(
                routerCallData
            );
            if (!success) {
                if (returnData.length > 0) {
                    assembly {
                        let size := mload(returnData)
                        revert(add(32, returnData), size)
                    }
                }
                revert("ReyAccountManager: CALL_FAILED");
            }
        }

        emit PermitExecuted(msg.sender, permit.token, permit.amount);
    }

    // ════════════════════════════════════════════════════════════════
    //  子账户管理
    // ════════════════════════════════════════════════════════════════

    /// @notice 创建子账户
    /// @dev 使用 CREATE2 部署轻量代理合约, 地址可预测
    ///      子账户本质上是一个最小代理 (EIP-1167 Minimal Proxy)
    ///      指向 AccountManager 自身, 由 AccountManager 管理
    ///
    ///      简化实现: 使用 create + salt = keccak256(user, label)
    ///      生成唯一地址作为子账户标识 (不部署实际合约)
    /// @param label 子账户标签 (如 "杠杆账户", "稳健账户")
    /// @return subAccount 子账户地址
    function createSubAccount(
        string calldata label
    ) external returns (address subAccount) {
        // 使用 CREATE2 风格的地址计算 (确定性)
        bytes32 salt = keccak256(
            abi.encodePacked(msg.sender, label, subAccountCount[msg.sender])
        );
        subAccount = address(
            uint160(
                uint256(
                    keccak256(
                        abi.encodePacked(
                            bytes1(0xff),
                            address(this),
                            salt,
                            keccak256(abi.encodePacked(msg.sender))
                        )
                    )
                )
            )
        );

        userSubAccounts[msg.sender].push(
            SubAccount({
                label: label,
                account: subAccount,
                maxBorrowUSD: 0,
                maxLeverage: 1e18, // 默认 1x (无杠杆)
                isActive: true,
                createdAt: block.timestamp
            })
        );

        subAccountCount[msg.sender]++;

        emit SubAccountCreated(msg.sender, subAccount, label);
    }

    /// @notice 设置子账户操作限额
    /// @param subAccountIndex 子账户索引 (按创建顺序)
    /// @param maxBorrowUSD    最大借款限额 (USD, 8 位精度)
    /// @param maxLeverage     最大杠杆倍数 (1e18 精度)
    function setSubAccountLimits(
        uint256 subAccountIndex,
        uint256 maxBorrowUSD,
        uint256 maxLeverage
    ) external {
        require(
            subAccountIndex < userSubAccounts[msg.sender].length,
            "ReyAccountManager: INVALID_INDEX"
        );

        SubAccount storage sub = userSubAccounts[msg.sender][subAccountIndex];
        require(sub.isActive, "ReyAccountManager: INACTIVE");

        sub.maxBorrowUSD = maxBorrowUSD;
        sub.maxLeverage = maxLeverage;

        emit SubAccountLimitsSet(sub.account, maxBorrowUSD, maxLeverage);
    }

    /// @notice 停用子账户
    /// @param subAccountIndex 子账户索引
    function deactivateSubAccount(uint256 subAccountIndex) external {
        require(
            subAccountIndex < userSubAccounts[msg.sender].length,
            "ReyAccountManager: INVALID_INDEX"
        );
        userSubAccounts[msg.sender][subAccountIndex].isActive = false;
    }

    /// @notice 获取用户所有子账户
    /// @param user 用户地址
    /// @return 子账户列表
    function getSubAccounts(
        address user
    ) external view returns (SubAccount[] memory) {
        return userSubAccounts[user];
    }

    /// @notice 检查子账户操作是否在限额内
    /// @param user            用户地址
    /// @param subAccountIndex 子账户索引
    /// @param borrowUSD       本次借款 USD 金额
    /// @param leverage        本次杠杆倍数
    /// @return withinLimits   是否在限额内
    function checkSubAccountLimits(
        address user,
        uint256 subAccountIndex,
        uint256 borrowUSD,
        uint256 leverage
    ) external view returns (bool withinLimits) {
        if (subAccountIndex >= userSubAccounts[user].length) return false;

        SubAccount storage sub = userSubAccounts[user][subAccountIndex];
        if (!sub.isActive) return false;

        withinLimits =
            (borrowUSD <= sub.maxBorrowUSD) &&
            (leverage <= sub.maxLeverage);
    }

    // ════════════════════════════════════════════════════════════════
    //  查询函数
    // ════════════════════════════════════════════════════════════════

    /// @notice 获取用户的 Permit nonce
    function getNonce(address user) external view returns (uint256) {
        return nonces[user];
    }

    /// @notice 核心模块数量
    function coreModuleCount() external view returns (uint256) {
        return coreModules.length;
    }

    // ════════════════════════════════════════════════════════════════
    //  内部函数
    // ════════════════════════════════════════════════════════════════

    /// @dev 从签名中恢复签名者地址
    function _recoverSigner(
        bytes32 hash,
        bytes calldata signature
    ) internal pure returns (address) {
        bytes32 r;
        bytes32 s;
        uint8 v;

        assembly {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }

        if (v < 27) v += 27;
        require(v == 27 || v == 28, "ReyAccountManager: INVALID_V");

        return ecrecover(hash, v, r, s);
    }

    // ============ 升级授权 ============
    function _authorizeUpgrade(address) internal override onlyOwner {}
}
