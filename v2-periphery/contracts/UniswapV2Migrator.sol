pragma solidity =0.6.6;

import '@uniswap/lib/contracts/libraries/TransferHelper.sol';

import './interfaces/IUniswapV2Migrator.sol';
import './interfaces/V1/IUniswapV1Factory.sol';
import './interfaces/V1/IUniswapV1Exchange.sol';
import './interfaces/IUniswapV2Router01.sol';
import './interfaces/IERC20.sol';

// Migrator 用于把用户在 Uniswap V1 的 ETH-token 流动性迁移到 V2 的 token-WETH Pair。
// 它不是常规交易入口，只服务从 V1 removeLiquidity 到 V2 addLiquidityETH 的一次性迁移流程。
contract UniswapV2Migrator is IUniswapV2Migrator {
    // V1 Factory，用于根据 token 找到对应的 V1 Exchange。
    IUniswapV1Factory immutable factoryV1;
    // V2 Router01，用于向 V2 添加 token-ETH 流动性。
    IUniswapV2Router01 immutable router;

    /// @notice 部署迁移器，并绑定 V1 Factory 与 V2 Router。
    /// @param _factoryV1 Uniswap V1 Factory 地址。
    /// @param _router Uniswap V2 Router01 地址。
    constructor(address _factoryV1, address _router) public {
        // 保存 V1 Factory 接口。
        factoryV1 = IUniswapV1Factory(_factoryV1);
        // 保存 V2 Router 接口。
        router = IUniswapV2Router01(_router);
    }

    // needs to accept ETH from any v1 exchange and the router. ideally this could be enforced, as in the router,
    // but it's not possible because it requires a call to the v1 factory, which takes too much gas
    /// @notice 接收迁移过程中从 V1 Exchange 或 Router 退回的 ETH。
    /// @dev 理论上可限制发送方，但校验 V1 Exchange 需要额外 Factory 调用，gas 成本过高，因此这里放开接收。
    receive() external payable {}

    /// @notice 把调用者在 V1 某个 token Exchange 中的全部流动性迁移到 V2。
    /// @dev 用户需要先授权本合约转移其 V1 liquidity token；流程是：
    ///      1. 取出用户全部 V1 LP；
    ///      2. 在 V1 removeLiquidity 得到 ETH 和 token；
    ///      3. 授权 Router 使用 token，并调用 addLiquidityETH 加入 V2；
    ///      4. 把未用完的 token 或 ETH 退回用户。
    /// @param token 要迁移的 V1/V2 token 地址。
    /// @param amountTokenMin 添加 V2 流动性时接受的最小 token 数量。
    /// @param amountETHMin 添加 V2 流动性时接受的最小 ETH 数量。
    /// @param to 接收 V2 LP token 的地址。
    /// @param deadline V2 Router 添加流动性的截止时间。
    function migrate(address token, uint amountTokenMin, uint amountETHMin, address to, uint deadline)
        external
        override
    {
        // 通过 V1 Factory 找到 token 对应的 V1 Exchange。
        IUniswapV1Exchange exchangeV1 = IUniswapV1Exchange(factoryV1.getExchange(token));
        // 迁移用户在该 V1 Exchange 中的全部 LP 余额。
        uint liquidityV1 = exchangeV1.balanceOf(msg.sender);
        // 把用户 V1 LP token 转到 Migrator；用户必须提前 approve。
        require(exchangeV1.transferFrom(msg.sender, address(this), liquidityV1), 'TRANSFER_FROM_FAILED');
        // 从 V1 移除流动性，得到 ETH 和 token；这里 min 都传 1，最终滑点由 V2 addLiquidityETH 参数控制。
        (uint amountETHV1, uint amountTokenV1) = exchangeV1.removeLiquidity(liquidityV1, 1, 1, uint(-1));
        // 授权 V2 Router 使用迁移器持有的 token。
        TransferHelper.safeApprove(token, address(router), amountTokenV1);
        // 把 V1 取出的 token 和 ETH 添加到 V2 token-WETH Pair，并把 V2 LP 发给 to。
        (uint amountTokenV2, uint amountETHV2,) = router.addLiquidityETH{value: amountETHV1}(
            token,
            amountTokenV1,
            amountTokenMin,
            amountETHMin,
            to,
            deadline
        );
        if (amountTokenV1 > amountTokenV2) {
            // 如果 token 没有全部用完，先把 Router 授权清零，减少残留 allowance 风险。
            TransferHelper.safeApprove(token, address(router), 0); // be a good blockchain citizen, reset allowance to 0
            // 退回未用完的 token。
            TransferHelper.safeTransfer(token, msg.sender, amountTokenV1 - amountTokenV2);
        } else if (amountETHV1 > amountETHV2) {
            // addLiquidityETH guarantees that all of amountETHV1 or amountTokenV1 will be used, hence this else is safe
            // 如果 ETH 没有全部用完，退回未用完的 ETH。
            TransferHelper.safeTransferETH(msg.sender, amountETHV1 - amountETHV2);
        }
    }
}
