// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "../libraries/Math.sol";
import "../libraries/UQ112x112.sol";
import "../interfaces/IReyPair.sol";
import "../interfaces/IReyFactory.sol";
import "../interfaces/IFlashSwapCallee.sol";

/// @title ReyPair - AMM 交易对
/// @notice 恒定乘积做市商 (x * y = k)，UniswapV2 风格
/// @dev 🔒 不可变合约 — 交易对逻辑简单且经过充分验证，不需要升级
///
/// 手续费分配:
///   0.3% 总手续费
///   ├── 0.25% → LP 提供者（自动累积到储备）
///   └── 0.05% → 协议金库（通过 mintFee 机制，在 mint/burn 时结算）
///
/// TWAP (时间加权平均价格):
///   使用 price{0,1}CumulativeLast 累加器
///   外部合约可计算任意时间段的 TWAP
///   PriceOracle (Phase 2) 将接入此数据
contract ReyPair is IReyPair, ERC20, ReentrancyGuard {
    using UQ112x112 for uint224;

    // ============ 常量 ============

    /// @notice 最小流动性，永久锁定在零地址防止首笔流动性攻击
    uint256 public constant override MINIMUM_LIQUIDITY = 1000;

    // ============ 状态变量 ============

    address public override factory;
    address public override token0;
    address public override token1;

    uint112 private reserve0;
    uint112 private reserve1;
    uint32  private blockTimestampLast;

    /// @notice TWAP 累加器: token0 以 token1 计价的累积价格
    uint256 public override price0CumulativeLast;
    /// @notice TWAP 累加器: token1 以 token0 计价的累积价格
    uint256 public override price1CumulativeLast;

    /// @notice 上一次 mint/burn 时的 k 值，用于计算协议手续费
    uint256 public override kLast;

    // ============ 构造函数 ============

    constructor() ERC20("ReySwap LP Token", "REY-LP") {
        factory = msg.sender;
    }

    /// @notice 初始化交易对的两个代币（由 Factory 调用一次）
    function initialize(address _token0, address _token1) external override {
        require(msg.sender == factory, "ReyPair: FORBIDDEN");
        token0 = _token0;
        token1 = _token1;
    }

    // ============ 查询 ============

    /// @inheritdoc IReyPair
    function getReserves() public view override returns (
        uint112 _reserve0,
        uint112 _reserve1,
        uint32 _blockTimestampLast
    ) {
        _reserve0 = reserve0;
        _reserve1 = reserve1;
        _blockTimestampLast = blockTimestampLast;
    }

    // ============ 核心操作 ============

    /// @notice 添加流动性 — 铸造 LP Token
    /// @dev 调用前需先将 token0 和 token1 转入本合约
    /// @param to LP Token 接收地址
    /// @return liquidity 铸造的 LP Token 数量
    function mint(address to) external override nonReentrant returns (uint256 liquidity) {
        (uint112 _reserve0, uint112 _reserve1,) = getReserves();
        uint256 balance0 = IERC20(token0).balanceOf(address(this));
        uint256 balance1 = IERC20(token1).balanceOf(address(this));
        uint256 amount0 = balance0 - _reserve0;
        uint256 amount1 = balance1 - _reserve1;

        // 铸造协议手续费（如果 feeTo 已设置）
        bool feeOn = _mintFee(_reserve0, _reserve1);
        uint256 _totalSupply = totalSupply();

        if (_totalSupply == 0) {
            // 首次添加流动性: LP = sqrt(amount0 * amount1) - MINIMUM_LIQUIDITY
            liquidity = Math.sqrt(amount0 * amount1) - MINIMUM_LIQUIDITY;
            _mint(address(0xdead), MINIMUM_LIQUIDITY); // 永久锁定最小流动性
        } else {
            // 后续添加: LP = min(amount0/reserve0, amount1/reserve1) * totalSupply
            liquidity = Math.min(
                (amount0 * _totalSupply) / _reserve0,
                (amount1 * _totalSupply) / _reserve1
            );
        }
        require(liquidity > 0, "ReyPair: INSUFFICIENT_LIQUIDITY_MINTED");

        _mint(to, liquidity);
        _update(balance0, balance1, _reserve0, _reserve1);

        if (feeOn) kLast = uint256(reserve0) * reserve1;
        emit Mint(msg.sender, amount0, amount1);
    }

    /// @notice 移除流动性 — 销毁 LP Token 换回底层代币
    /// @dev 调用前需先将 LP Token 转入本合约
    /// @param to 底层代币接收地址
    /// @return amount0 返还的 token0 数量
    /// @return amount1 返还的 token1 数量
    function burn(address to) external override nonReentrant returns (uint256 amount0, uint256 amount1) {
        (uint112 _reserve0, uint112 _reserve1,) = getReserves();
        address _token0 = token0;
        address _token1 = token1;
        uint256 balance0 = IERC20(_token0).balanceOf(address(this));
        uint256 balance1 = IERC20(_token1).balanceOf(address(this));
        uint256 liquidity = balanceOf(address(this));

        bool feeOn = _mintFee(_reserve0, _reserve1);
        uint256 _totalSupply = totalSupply();

        // 按比例计算应返还的底层代币数量
        amount0 = (liquidity * balance0) / _totalSupply;
        amount1 = (liquidity * balance1) / _totalSupply;
        require(amount0 > 0 && amount1 > 0, "ReyPair: INSUFFICIENT_LIQUIDITY_BURNED");

        _burn(address(this), liquidity);
        _safeTransfer(_token0, to, amount0);
        _safeTransfer(_token1, to, amount1);

        balance0 = IERC20(_token0).balanceOf(address(this));
        balance1 = IERC20(_token1).balanceOf(address(this));

        _update(balance0, balance1, _reserve0, _reserve1);
        if (feeOn) kLast = uint256(reserve0) * reserve1;
        emit Burn(msg.sender, amount0, amount1, to);
    }

    /// @notice 兑换代币 — 支持闪电兑换 (Flash Swap)
    /// @dev 至少一个 amountOut > 0
    ///      如果 data.length > 0，会回调 to.reySwapCall() 实现闪电兑换
    /// @param amount0Out 输出的 token0 数量
    /// @param amount1Out 输出的 token1 数量
    /// @param to         接收地址
    /// @param data       闪电兑换回调数据（空 = 普通兑换）
    function swap(
        uint256 amount0Out,
        uint256 amount1Out,
        address to,
        bytes calldata data
    ) external override nonReentrant {
        require(amount0Out > 0 || amount1Out > 0, "ReyPair: INSUFFICIENT_OUTPUT_AMOUNT");
        (uint112 _reserve0, uint112 _reserve1,) = getReserves();
        require(amount0Out < _reserve0 && amount1Out < _reserve1, "ReyPair: INSUFFICIENT_LIQUIDITY");

        uint256 balance0;
        uint256 balance1;
        {
            address _token0 = token0;
            address _token1 = token1;
            require(to != _token0 && to != _token1, "ReyPair: INVALID_TO");

            // 乐观转账: 先发送输出代币
            if (amount0Out > 0) _safeTransfer(_token0, to, amount0Out);
            if (amount1Out > 0) _safeTransfer(_token1, to, amount1Out);

            // 闪电兑换回调
            if (data.length > 0) {
                IFlashSwapCallee(to).reySwapCall(msg.sender, amount0Out, amount1Out, data);
            }

            balance0 = IERC20(_token0).balanceOf(address(this));
            balance1 = IERC20(_token1).balanceOf(address(this));
        }

        // 计算实际输入量
        uint256 amount0In = balance0 > _reserve0 - amount0Out
            ? balance0 - (_reserve0 - amount0Out)
            : 0;
        uint256 amount1In = balance1 > _reserve1 - amount1Out
            ? balance1 - (_reserve1 - amount1Out)
            : 0;
        require(amount0In > 0 || amount1In > 0, "ReyPair: INSUFFICIENT_INPUT_AMOUNT");

        {
            // 验证恒定乘积不变量 (扣除 0.3% 手续费)
            // balance_adjusted = balance * 1000 - amountIn * 3
            uint256 balance0Adjusted = balance0 * 1000 - amount0In * 3;
            uint256 balance1Adjusted = balance1 * 1000 - amount1In * 3;
            require(
                balance0Adjusted * balance1Adjusted >= uint256(_reserve0) * uint256(_reserve1) * 1000000,
                "ReyPair: K"
            );
        }

        _update(balance0, balance1, _reserve0, _reserve1);
        emit Swap(msg.sender, amount0In, amount1In, amount0Out, amount1Out, to);
    }

    /// @notice 强制同步余额到储备（处理直接转账导致的不一致）
    function skim(address to) external override nonReentrant {
        address _token0 = token0;
        address _token1 = token1;
        _safeTransfer(_token0, to, IERC20(_token0).balanceOf(address(this)) - reserve0);
        _safeTransfer(_token1, to, IERC20(_token1).balanceOf(address(this)) - reserve1);
    }

    /// @notice 强制将储备同步到当前余额
    function sync() external override nonReentrant {
        _update(
            IERC20(token0).balanceOf(address(this)),
            IERC20(token1).balanceOf(address(this)),
            reserve0,
            reserve1
        );
    }

    // ============ 内部函数 ============

    /// @dev 更新储备量并累加 TWAP 价格
    function _update(uint256 balance0, uint256 balance1, uint112 _reserve0, uint112 _reserve1) private {
        require(balance0 <= type(uint112).max && balance1 <= type(uint112).max, "ReyPair: OVERFLOW");

        uint32 blockTimestamp = uint32(block.timestamp % 2 ** 32);
        uint32 timeElapsed;
        unchecked {
            timeElapsed = blockTimestamp - blockTimestampLast;
        }

        // 累加 TWAP 价格（仅当时间流逝且储备非零时）
        if (timeElapsed > 0 && _reserve0 != 0 && _reserve1 != 0) {
            unchecked {
                // 溢出是预期行为 — TWAP 使用差值计算
                price0CumulativeLast += uint256(UQ112x112.encode(_reserve1).uqdiv(_reserve0)) * timeElapsed;
                price1CumulativeLast += uint256(UQ112x112.encode(_reserve0).uqdiv(_reserve1)) * timeElapsed;
            }
        }

        reserve0 = uint112(balance0);
        reserve1 = uint112(balance1);
        blockTimestampLast = blockTimestamp;

        emit Sync(reserve0, reserve1);
    }

    /// @dev 铸造协议手续费 (0.05% 交易量)
    ///      协议费 = LP 增长的 1/6（因为 0.05/0.3 ≈ 1/6）
    ///      通过 mint 额外 LP Token 给 feeTo 实现
    function _mintFee(uint112 _reserve0, uint112 _reserve1) private returns (bool feeOn) {
        address feeTo = IReyFactory(factory).feeTo();
        feeOn = feeTo != address(0);
        uint256 _kLast = kLast;
        if (feeOn) {
            if (_kLast != 0) {
                uint256 rootK = Math.sqrt(uint256(_reserve0) * uint256(_reserve1));
                uint256 rootKLast = Math.sqrt(_kLast);
                if (rootK > rootKLast) {
                    uint256 numerator = totalSupply() * (rootK - rootKLast);
                    uint256 denominator = rootK * 5 + rootKLast;
                    uint256 liquidity = numerator / denominator;
                    if (liquidity > 0) _mint(feeTo, liquidity);
                }
            }
        } else if (_kLast != 0) {
            kLast = 0;
        }
    }

    /// @dev 安全代币转账
    function _safeTransfer(address token, address to, uint256 value) private {
        (bool success, bytes memory data) = token.call(
            abi.encodeWithSelector(IERC20.transfer.selector, to, value)
        );
        require(success && (data.length == 0 || abi.decode(data, (bool))), "ReyPair: TRANSFER_FAILED");
    }
}
