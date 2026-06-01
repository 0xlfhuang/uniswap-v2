pragma solidity >=0.5.0;

import '@uniswap/v2-core/contracts/interfaces/IUniswapV2Pair.sol';
import '@uniswap/lib/contracts/libraries/FixedPoint.sol';

// library with helper methods for oracles that are concerned with computing average prices
// 预言机辅助库：读取 Pair 的累计价格，并在 Pair 尚未 sync 的情况下用当前 reserve 做“反事实”累计。
library UniswapV2OracleLibrary {
    // FixedPoint.fraction 用于生成 UQ112x112 定点价格。
    using FixedPoint for *;

    // helper function that returns the current block timestamp within the range of uint32, i.e. [0, 2**32 - 1]
    /// @notice 返回 uint32 范围内的当前区块时间戳。
    /// @dev 与 Pair 中 blockTimestampLast 的取模方式一致，允许 2**32 周期自然回绕。
    /// @return 当前时间戳的低 32 位。
    function currentBlockTimestamp() internal view returns (uint32) {
        return uint32(block.timestamp % 2 ** 32);
    }

    // produces the cumulative price using counterfactuals to save gas and avoid a call to sync.
    /// @notice 获取当前时刻的累计价格。
    /// @dev 如果当前区块时间晚于 Pair 上次更新时间，则不调用 sync，
    ///      而是用当前 reserve 和经过时间临时补上累计值，节省 gas 且不改变链上状态。
    /// @param pair Pair 合约地址。
    /// @return price0Cumulative token0 价格累计值。
    /// @return price1Cumulative token1 价格累计值。
    /// @return blockTimestamp 当前 uint32 时间戳。
    function currentCumulativePrices(
        address pair
    ) internal view returns (uint price0Cumulative, uint price1Cumulative, uint32 blockTimestamp) {
        // 当前时间戳，和 Pair 的 uint32 时间戳口径保持一致。
        blockTimestamp = currentBlockTimestamp();
        // 读取 Pair 已经存储的累计价格。
        price0Cumulative = IUniswapV2Pair(pair).price0CumulativeLast();
        price1Cumulative = IUniswapV2Pair(pair).price1CumulativeLast();

        // if time has elapsed since the last update on the pair, mock the accumulated price values
        // 读取 reserve 和 Pair 上次更新时间。
        (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast) = IUniswapV2Pair(pair).getReserves();
        if (blockTimestampLast != blockTimestamp) {
            // subtraction overflow is desired
            // uint32 减法允许回绕，和 Pair._update 的设计一致。
            uint32 timeElapsed = blockTimestamp - blockTimestampLast;
            // addition overflow is desired
            // counterfactual
            // 反事实累计 price0 = reserve1/reserve0 * timeElapsed，不写回 Pair。
            price0Cumulative += uint(FixedPoint.fraction(reserve1, reserve0)._x) * timeElapsed;
            // counterfactual
            // 反事实累计 price1 = reserve0/reserve1 * timeElapsed，不写回 Pair。
            price1Cumulative += uint(FixedPoint.fraction(reserve0, reserve1)._x) * timeElapsed;
        }
    }
}
