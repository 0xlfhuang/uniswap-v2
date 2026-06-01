pragma solidity >=0.5.0;

import '@uniswap/v2-core/contracts/interfaces/IUniswapV2Pair.sol';

import "./SafeMath.sol";

// Router 使用的核心数学库：负责 token 排序、Pair 地址计算、reserve 查询和 swap 报价。
library UniswapV2Library {
    // SafeMath 防止 uint 溢出或下溢。
    using SafeMath for uint;

    // returns sorted token addresses, used to handle return values from pairs sorted in this order
    /// @notice 按地址大小排序两个 token，得到 Pair 内部使用的 token0/token1 顺序。
    /// @dev Uniswap V2 Pair 永远按地址排序保存 token，Router 通过该函数屏蔽用户传参顺序差异。
    /// @param tokenA 第一个 token 地址。
    /// @param tokenB 第二个 token 地址。
    /// @return token0 地址较小的 token。
    /// @return token1 地址较大的 token。
    function sortTokens(address tokenA, address tokenB) internal pure returns (address token0, address token1) {
        // 两个 token 必须不同。
        require(tokenA != tokenB, 'UniswapV2Library: IDENTICAL_ADDRESSES');
        // Solidity 中 address 可按数值大小比较，用于确定稳定排序。
        (token0, token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        // 排序后 token0 非 0 可排除任一输入为 0 地址的情况。
        require(token0 != address(0), 'UniswapV2Library: ZERO_ADDRESS');
    }

    // calculates the CREATE2 address for a pair without making any external calls
    /// @notice 离线计算某个 token pair 对应的 Pair 合约地址。
    /// @dev 与 Factory.createPair 的 CREATE2 公式一致，不需要外部调用；
    ///      init code hash 必须与当前 v2-core Pair 字节码匹配。
    /// @param factory Factory 合约地址。
    /// @param tokenA 第一个 token 地址，顺序不限。
    /// @param tokenB 第二个 token 地址，顺序不限。
    /// @return pair 计算出的 Pair 地址。
    function pairFor(address factory, address tokenA, address tokenB) internal pure returns (address pair) {
        // 先排序，保证 A/B 和 B/A 得到同一个 salt。
        (address token0, address token1) = sortTokens(tokenA, tokenB);
        // CREATE2 地址 = keccak256(0xff, factory, salt, init_code_hash) 的低 20 字节。
        pair = address(uint(keccak256(abi.encodePacked(
                hex'ff',
                factory,
                keccak256(abi.encodePacked(token0, token1)),
                hex'96e8ac4277198ff8b6f785478aa9a39f403cb768dd02cbee326c3e7da348845f' // init code hash
            ))));
    }

    // fetches and sorts the reserves for a pair
    /// @notice 查询 Pair 储备，并按 tokenA/tokenB 的传入顺序返回。
    /// @dev Pair.getReserves 返回 token0/token1 顺序；本函数会转换成调用者期望的 tokenA/tokenB 顺序。
    /// @param factory Factory 合约地址。
    /// @param tokenA 第一个 token 地址。
    /// @param tokenB 第二个 token 地址。
    /// @return reserveA tokenA 对应储备。
    /// @return reserveB tokenB 对应储备。
    function getReserves(address factory, address tokenA, address tokenB) internal view returns (uint reserveA, uint reserveB) {
        // 取得 Pair 内部 token0。
        (address token0,) = sortTokens(tokenA, tokenB);
        // 从计算出的 Pair 地址读取原始 reserve0/reserve1。
        (uint reserve0, uint reserve1,) = IUniswapV2Pair(pairFor(factory, tokenA, tokenB)).getReserves();
        // 若 tokenA 是 token0，直接返回；否则交换顺序。
        (reserveA, reserveB) = tokenA == token0 ? (reserve0, reserve1) : (reserve1, reserve0);
    }

    // given some amount of an asset and pair reserves, returns an equivalent amount of the other asset
    /// @notice 按当前 reserve 比例计算等值的另一种 token 数量。
    /// @dev 不包含手续费，主要用于添加流动性时保持池子当前价格比例：amountB = amountA * reserveB / reserveA。
    /// @param amountA 已知 tokenA 数量。
    /// @param reserveA tokenA 储备。
    /// @param reserveB tokenB 储备。
    /// @return amountB 按储备比例匹配的 tokenB 数量。
    function quote(uint amountA, uint reserveA, uint reserveB) internal pure returns (uint amountB) {
        // 输入数量必须大于 0。
        require(amountA > 0, 'UniswapV2Library: INSUFFICIENT_AMOUNT');
        // 两侧储备必须都存在，否则无法按比例报价。
        require(reserveA > 0 && reserveB > 0, 'UniswapV2Library: INSUFFICIENT_LIQUIDITY');
        amountB = amountA.mul(reserveB) / reserveA;
    }

    // given an input amount of an asset and pair reserves, returns the maximum output amount of the other asset
    /// @notice 给定输入数量和池子储备，计算最大可输出数量。
    /// @dev 使用 0.3% 手续费后的恒定乘积公式：
    ///      amountInWithFee = amountIn * 997，amountOut = amountInWithFee*reserveOut/(reserveIn*1000+amountInWithFee)。
    /// @param amountIn 输入 token 数量。
    /// @param reserveIn 输入 token 的储备。
    /// @param reserveOut 输出 token 的储备。
    /// @return amountOut 最大输出 token 数量。
    function getAmountOut(uint amountIn, uint reserveIn, uint reserveOut) internal pure returns (uint amountOut) {
        require(amountIn > 0, 'UniswapV2Library: INSUFFICIENT_INPUT_AMOUNT');
        require(reserveIn > 0 && reserveOut > 0, 'UniswapV2Library: INSUFFICIENT_LIQUIDITY');
        // 输入部分乘以 997，表示扣掉 0.3% 手续费后进入 x*y=k 计算的有效输入。
        uint amountInWithFee = amountIn.mul(997);
        // 分子 = 有效输入 * 输出储备。
        uint numerator = amountInWithFee.mul(reserveOut);
        // 分母 = 输入储备*1000 + 有效输入。
        uint denominator = reserveIn.mul(1000).add(amountInWithFee);
        amountOut = numerator / denominator;
    }

    // given an output amount of an asset and pair reserves, returns a required input amount of the other asset
    /// @notice 给定目标输出数量和池子储备，反推所需输入数量。
    /// @dev 是 getAmountOut 的反向公式；最后 add(1) 向上取整，保证实际输入足够。
    /// @param amountOut 目标输出 token 数量。
    /// @param reserveIn 输入 token 的储备。
    /// @param reserveOut 输出 token 的储备。
    /// @return amountIn 所需输入 token 数量。
    function getAmountIn(uint amountOut, uint reserveIn, uint reserveOut) internal pure returns (uint amountIn) {
        require(amountOut > 0, 'UniswapV2Library: INSUFFICIENT_OUTPUT_AMOUNT');
        require(reserveIn > 0 && reserveOut > 0, 'UniswapV2Library: INSUFFICIENT_LIQUIDITY');
        // 分子包含 1000，用于还原手续费分母。
        uint numerator = reserveIn.mul(amountOut).mul(1000);
        // reserveOut - amountOut 是交换后的输出侧储备，乘 997 对应有效输入比例。
        uint denominator = reserveOut.sub(amountOut).mul(997);
        // 向上取整，避免整数除法向下取整导致输入不足。
        amountIn = (numerator / denominator).add(1);
    }

    // performs chained getAmountOut calculations on any number of pairs
    /// @notice 沿兑换路径正向计算固定输入在每一跳的输出数量。
    /// @dev 用于 exact-in swap；amounts[0] 是输入，amounts[last] 是最终输出。
    /// @param factory Factory 合约地址。
    /// @param amountIn 第一跳输入数量。
    /// @param path token 路径，长度至少为 2。
    /// @return amounts 每个路径节点对应的数量。
    function getAmountsOut(address factory, uint amountIn, address[] memory path) internal view returns (uint[] memory amounts) {
        require(path.length >= 2, 'UniswapV2Library: INVALID_PATH');
        amounts = new uint[](path.length);
        amounts[0] = amountIn;
        for (uint i; i < path.length - 1; i++) {
            // 每一跳都读取当前 Pair 储备。
            (uint reserveIn, uint reserveOut) = getReserves(factory, path[i], path[i + 1]);
            // 本跳输出作为下一跳输入。
            amounts[i + 1] = getAmountOut(amounts[i], reserveIn, reserveOut);
        }
    }

    // performs chained getAmountIn calculations on any number of pairs
    /// @notice 沿兑换路径反向计算固定最终输出需要的每一跳输入数量。
    /// @dev 用于 exact-out swap；amounts[last] 是目标输出，amounts[0] 是用户最多需要支付的输入。
    /// @param factory Factory 合约地址。
    /// @param amountOut 最后一跳目标输出数量。
    /// @param path token 路径，长度至少为 2。
    /// @return amounts 每个路径节点对应的数量。
    function getAmountsIn(address factory, uint amountOut, address[] memory path) internal view returns (uint[] memory amounts) {
        require(path.length >= 2, 'UniswapV2Library: INVALID_PATH');
        amounts = new uint[](path.length);
        amounts[amounts.length - 1] = amountOut;
        for (uint i = path.length - 1; i > 0; i--) {
            // 从后往前读取每一跳储备。
            (uint reserveIn, uint reserveOut) = getReserves(factory, path[i - 1], path[i]);
            // 为了得到 amounts[i] 输出，反推前一跳需要 amounts[i-1] 输入。
            amounts[i - 1] = getAmountIn(amounts[i], reserveIn, reserveOut);
        }
    }
}
