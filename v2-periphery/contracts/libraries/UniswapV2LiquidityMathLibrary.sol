pragma solidity >=0.5.0;

import '@uniswap/v2-core/contracts/interfaces/IUniswapV2Pair.sol';
import '@uniswap/v2-core/contracts/interfaces/IUniswapV2Factory.sol';
import '@uniswap/lib/contracts/libraries/Babylonian.sol';
import '@uniswap/lib/contracts/libraries/FullMath.sol';

import './SafeMath.sol';
import './UniswapV2Library.sol';

// library containing some math for dealing with the liquidity shares of a pair, e.g. computing their exact value
// in terms of the underlying tokens
// LP 份额价值计算库：用于估算一段 LP token 在当前储备或外部真实价格套利后的底层资产价值。
library UniswapV2LiquidityMathLibrary {
    // SafeMath 防止 uint256 溢出或下溢。
    using SafeMath for uint256;

    // computes the direction and magnitude of the profit-maximizing trade
    /// @notice 根据外部真实价格，计算把池子价格推向套利均衡所需的交易方向和输入量。
    /// @dev 如果池内价格已经不偏离真实价格到可套利程度，返回 amountIn=0。
    /// @param truePriceTokenA 外部观察到的 tokenA 真实价格分子。
    /// @param truePriceTokenB 外部观察到的 tokenB 真实价格分母。
    /// @param reserveA 当前 tokenA 储备。
    /// @param reserveB 当前 tokenB 储备。
    /// @return aToB true 表示应输入 tokenA 换出 tokenB；false 表示反向。
    /// @return amountIn 达到利润最大化价格所需的输入数量。
    function computeProfitMaximizingTrade(
        uint256 truePriceTokenA,
        uint256 truePriceTokenB,
        uint256 reserveA,
        uint256 reserveB
    ) pure internal returns (bool aToB, uint256 amountIn) {
        // 比较池内隐含价格和外部真实价格，决定套利方向。
        aToB = FullMath.mulDiv(reserveA, truePriceTokenB, reserveB) < truePriceTokenA;

        // 当前恒定乘积 k。
        uint256 invariant = reserveA.mul(reserveB);

        // 推导自含 0.3% 手续费的恒定乘积公式，计算套利后目标储备的一侧规模。
        uint256 leftSide = Babylonian.sqrt(
            FullMath.mulDiv(
                invariant.mul(1000),
                aToB ? truePriceTokenA : truePriceTokenB,
                (aToB ? truePriceTokenB : truePriceTokenA).mul(997)
            )
        );
        // 当前输入侧储备按手续费比例折算后的基准。
        uint256 rightSide = (aToB ? reserveA.mul(1000) : reserveB.mul(1000)) / 997;

        // 若目标规模不大于当前规模，说明无需套利输入。
        if (leftSide < rightSide) return (false, 0);

        // compute the amount that must be sent to move the price to the profit-maximizing price
        // 套利输入量 = 目标输入侧规模 - 当前输入侧规模。
        amountIn = leftSide.sub(rightSide);
    }

    // gets the reserves after an arbitrage moves the price to the profit-maximizing ratio given an externally observed true price
    /// @notice 模拟套利者把池子价格推向外部真实价格后的 reserve。
    /// @dev 只做 view 计算，不真正执行 swap；用于用更抗操纵的价格估算 LP 价值。
    /// @param factory Factory 合约地址。
    /// @param tokenA 第一个 token 地址。
    /// @param tokenB 第二个 token 地址。
    /// @param truePriceTokenA 外部真实价格中的 tokenA 权重。
    /// @param truePriceTokenB 外部真实价格中的 tokenB 权重。
    /// @return reserveA 套利后估算的 tokenA 储备。
    /// @return reserveB 套利后估算的 tokenB 储备。
    function getReservesAfterArbitrage(
        address factory,
        address tokenA,
        address tokenB,
        uint256 truePriceTokenA,
        uint256 truePriceTokenB
    ) view internal returns (uint256 reserveA, uint256 reserveB) {
        // first get reserves before the swap
        // 先读取当前真实 Pair 储备。
        (reserveA, reserveB) = UniswapV2Library.getReserves(factory, tokenA, tokenB);

        require(reserveA > 0 && reserveB > 0, 'UniswapV2ArbitrageLibrary: ZERO_PAIR_RESERVES');

        // then compute how much to swap to arb to the true price
        // 计算套利方向和输入量。
        (bool aToB, uint256 amountIn) = computeProfitMaximizingTrade(truePriceTokenA, truePriceTokenB, reserveA, reserveB);

        // 无需套利时直接返回当前 reserve。
        if (amountIn == 0) {
            return (reserveA, reserveB);
        }

        // now affect the trade to the reserves
        if (aToB) {
            // 输入 tokenA，输出 tokenB，按 V2 swap 公式计算输出。
            uint amountOut = UniswapV2Library.getAmountOut(amountIn, reserveA, reserveB);
            reserveA += amountIn;
            reserveB -= amountOut;
        } else {
            // 输入 tokenB，输出 tokenA。
            uint amountOut = UniswapV2Library.getAmountOut(amountIn, reserveB, reserveA);
            reserveB += amountIn;
            reserveA -= amountOut;
        }
    }

    // computes liquidity value given all the parameters of the pair
    /// @notice 在给定 Pair 参数下，计算一段 LP token 对应的两种底层资产数量。
    /// @dev 如果协议手续费开启且 kLast>0，需要先模拟 Pair._mintFee 对 totalSupply 的稀释影响。
    /// @param reservesA tokenA 储备。
    /// @param reservesB tokenB 储备。
    /// @param totalSupply LP token 总供应量。
    /// @param liquidityAmount 要估值的 LP token 数量。
    /// @param feeOn 协议手续费是否开启。
    /// @param kLast Pair 上次流动性事件后的 reserve0*reserve1。
    /// @return tokenAAmount 该 LP 份额对应的 tokenA 数量。
    /// @return tokenBAmount 该 LP 份额对应的 tokenB 数量。
    function computeLiquidityValue(
        uint256 reservesA,
        uint256 reservesB,
        uint256 totalSupply,
        uint256 liquidityAmount,
        bool feeOn,
        uint kLast
    ) internal pure returns (uint256 tokenAAmount, uint256 tokenBAmount) {
        if (feeOn && kLast > 0) {
            // 当前 sqrt(k)。
            uint rootK = Babylonian.sqrt(reservesA.mul(reservesB));
            // 上次记录的 sqrt(kLast)。
            uint rootKLast = Babylonian.sqrt(kLast);
            if (rootK > rootKLast) {
                // 按 Pair._mintFee 同款公式计算协议应增发的 LP 数量。
                uint numerator1 = totalSupply;
                uint numerator2 = rootK.sub(rootKLast);
                uint denominator = rootK.mul(5).add(rootKLast);
                uint feeLiquidity = FullMath.mulDiv(numerator1, numerator2, denominator);
                // 协议 LP 增发会稀释所有 LP 的份额，因此估值前先增加 totalSupply。
                totalSupply = totalSupply.add(feeLiquidity);
            }
        }
        // LP 价值 = 储备 * LP 数量 / 总供应量。
        return (reservesA.mul(liquidityAmount) / totalSupply, reservesB.mul(liquidityAmount) / totalSupply);
    }

    // get all current parameters from the pair and compute value of a liquidity amount
    // **note this is subject to manipulation, e.g. sandwich attacks**. prefer passing a manipulation resistant price to
    // #getLiquidityValueAfterArbitrageToPrice
    /// @notice 使用当前 Pair 储备估算 LP token 价值。
    /// @dev 当前 reserve 可被短时操纵；高价值场景应使用 getLiquidityValueAfterArbitrageToPrice。
    /// @param factory Factory 合约地址。
    /// @param tokenA 第一个 token 地址。
    /// @param tokenB 第二个 token 地址。
    /// @param liquidityAmount 要估值的 LP token 数量。
    /// @return tokenAAmount 该 LP 份额对应的 tokenA 数量。
    /// @return tokenBAmount 该 LP 份额对应的 tokenB 数量。
    function getLiquidityValue(
        address factory,
        address tokenA,
        address tokenB,
        uint256 liquidityAmount
    ) internal view returns (uint256 tokenAAmount, uint256 tokenBAmount) {
        // 读取当前储备。
        (uint256 reservesA, uint256 reservesB) = UniswapV2Library.getReserves(factory, tokenA, tokenB);
        // 计算 Pair 地址并绑定接口。
        IUniswapV2Pair pair = IUniswapV2Pair(UniswapV2Library.pairFor(factory, tokenA, tokenB));
        // Factory.feeTo 非 0 表示协议手续费开启。
        bool feeOn = IUniswapV2Factory(factory).feeTo() != address(0);
        // 只有手续费开启时 kLast 才影响 LP 稀释。
        uint kLast = feeOn ? pair.kLast() : 0;
        uint totalSupply = pair.totalSupply();
        return computeLiquidityValue(reservesA, reservesB, totalSupply, liquidityAmount, feeOn, kLast);
    }

    // given two tokens, tokenA and tokenB, and their "true price", i.e. the observed ratio of value of token A to token B,
    // and a liquidity amount, returns the value of the liquidity in terms of tokenA and tokenB
    /// @notice 先按外部真实价格模拟套利后的 reserve，再估算 LP token 价值。
    /// @dev 通过把池价拉回 truePrice 的方式降低直接使用当前 reserve 带来的操纵风险。
    /// @param factory Factory 合约地址。
    /// @param tokenA 第一个 token 地址。
    /// @param tokenB 第二个 token 地址。
    /// @param truePriceTokenA 外部真实价格中的 tokenA 权重。
    /// @param truePriceTokenB 外部真实价格中的 tokenB 权重。
    /// @param liquidityAmount 要估值的 LP token 数量。
    /// @return tokenAAmount 该 LP 份额对应的 tokenA 数量。
    /// @return tokenBAmount 该 LP 份额对应的 tokenB 数量。
    function getLiquidityValueAfterArbitrageToPrice(
        address factory,
        address tokenA,
        address tokenB,
        uint256 truePriceTokenA,
        uint256 truePriceTokenB,
        uint256 liquidityAmount
    ) internal view returns (
        uint256 tokenAAmount,
        uint256 tokenBAmount
    ) {
        bool feeOn = IUniswapV2Factory(factory).feeTo() != address(0);
        IUniswapV2Pair pair = IUniswapV2Pair(UniswapV2Library.pairFor(factory, tokenA, tokenB));
        uint kLast = feeOn ? pair.kLast() : 0;
        uint totalSupply = pair.totalSupply();

        // this also checks that totalSupply > 0
        // liquidityAmount 必须有效，且不能超过总供应量。
        require(totalSupply >= liquidityAmount && liquidityAmount > 0, 'ComputeLiquidityValue: LIQUIDITY_AMOUNT');

        // 先模拟套利后的 reserve。
        (uint reservesA, uint reservesB) = getReservesAfterArbitrage(factory, tokenA, tokenB, truePriceTokenA, truePriceTokenB);

        // 再按模拟 reserve 估算 LP 份额价值。
        return computeLiquidityValue(reservesA, reservesB, totalSupply, liquidityAmount, feeOn, kLast);
    }
}
