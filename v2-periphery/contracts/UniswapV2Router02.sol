pragma solidity =0.6.6;

import '@uniswap/v2-core/contracts/interfaces/IUniswapV2Factory.sol';
import '@uniswap/lib/contracts/libraries/TransferHelper.sol';

import './interfaces/IUniswapV2Router02.sol';
import './libraries/UniswapV2Library.sol';
import './libraries/SafeMath.sol';
import './interfaces/IERC20.sol';
import './interfaces/IWETH.sol';

// Router02 是用户常用的周边入口：负责代用户转账、包装/解包 ETH、计算路径报价，并调用 Pair 完成 mint/burn/swap。
// Router 本身不保存流动性和价格状态，真正的资产储备仍然在 v2-core 的 Pair 合约中。
contract UniswapV2Router02 is IUniswapV2Router02 {
    // SafeMath 用于防止 uint 运算溢出或下溢。
    using SafeMath for uint;

    // V2 Factory 地址，用于查询或创建 Pair。
    address public immutable override factory;
    // WETH 地址；Router 用它把原生 ETH 包装成 ERC20，以便 Pair 统一处理 token-token 交易。
    address public immutable override WETH;

    // 截止时间保护，防止交易在用户预期之外的时间被矿工或 MEV 延后执行。
    modifier ensure(uint deadline) {
        require(deadline >= block.timestamp, 'UniswapV2Router: EXPIRED');
        _;
    }

    /// @notice 部署 Router02，并绑定 Factory 与 WETH。
    /// @dev Router 无 owner，不持有长期状态；factory/WETH 在构造后不可变。
    /// @param _factory Uniswap V2 Factory 地址。
    /// @param _WETH WETH 合约地址。
    constructor(address _factory, address _WETH) public {
        factory = _factory;
        WETH = _WETH;
    }

    /// @notice 接收 ETH 的回退函数。
    /// @dev 只允许 WETH.withdraw 解包 ETH 时转入，避免用户误把 ETH 直接发送到 Router。
    receive() external payable {
        assert(msg.sender == WETH); // only accept ETH via fallback from the WETH contract
    }

    // **** ADD LIQUIDITY ****
    /// @notice 计算添加流动性时实际应该使用的两种 token 数量。
    /// @dev 如果 Pair 不存在会先创建；如果池子为空，直接使用期望数量；
    ///      如果已有储备，则按当前 reserve 比例匹配另一侧数量，多余资产不转入 Pair。
    /// @param tokenA 第一种 token 地址。
    /// @param tokenB 第二种 token 地址。
    /// @param amountADesired 用户希望投入的 tokenA 数量。
    /// @param amountBDesired 用户希望投入的 tokenB 数量。
    /// @param amountAMin 用户接受的 tokenA 最小投入量，用于滑点保护。
    /// @param amountBMin 用户接受的 tokenB 最小投入量，用于滑点保护。
    /// @return amountA 实际投入的 tokenA 数量。
    /// @return amountB 实际投入的 tokenB 数量。
    function _addLiquidity(
        address tokenA,
        address tokenB,
        uint amountADesired,
        uint amountBDesired,
        uint amountAMin,
        uint amountBMin
    ) internal virtual returns (uint amountA, uint amountB) {
        // create the pair if it doesn't exist yet
        // Pair 不存在时由 Router 触发 Factory 创建，用户不需要单独建池。
        if (IUniswapV2Factory(factory).getPair(tokenA, tokenB) == address(0)) {
            IUniswapV2Factory(factory).createPair(tokenA, tokenB);
        }
        // 按用户传入 tokenA/tokenB 的顺序返回 reserve，屏蔽 Pair 内部 token0/token1 排序。
        (uint reserveA, uint reserveB) = UniswapV2Library.getReserves(factory, tokenA, tokenB);
        if (reserveA == 0 && reserveB == 0) {
            // 空池首次加流动性，用户输入比例即初始价格。
            (amountA, amountB) = (amountADesired, amountBDesired);
        } else {
            // 已有池子时，按 reserveB/reserveA 计算 amountADesired 对应的最优 tokenB 数量。
            uint amountBOptimal = UniswapV2Library.quote(amountADesired, reserveA, reserveB);
            if (amountBOptimal <= amountBDesired) {
                // tokenB 足够，使用全部 tokenA 和匹配比例的 tokenB。
                require(amountBOptimal >= amountBMin, 'UniswapV2Router: INSUFFICIENT_B_AMOUNT');
                (amountA, amountB) = (amountADesired, amountBOptimal);
            } else {
                // tokenB 不足，反向按 tokenBDesired 计算所需 tokenA。
                uint amountAOptimal = UniswapV2Library.quote(amountBDesired, reserveB, reserveA);
                assert(amountAOptimal <= amountADesired);
                require(amountAOptimal >= amountAMin, 'UniswapV2Router: INSUFFICIENT_A_AMOUNT');
                (amountA, amountB) = (amountAOptimal, amountBDesired);
            }
        }
    }
    /// @notice 添加两个 ERC20 token 的流动性。
    /// @dev Router 先计算最优投入量，再把 token 从用户转到 Pair，最后调用 Pair.mint 铸造 LP token。
    /// @return amountA 实际投入的 tokenA 数量。
    /// @return amountB 实际投入的 tokenB 数量。
    /// @return liquidity 铸造给 to 的 LP token 数量。
    function addLiquidity(
        address tokenA,
        address tokenB,
        uint amountADesired,
        uint amountBDesired,
        uint amountAMin,
        uint amountBMin,
        address to,
        uint deadline
    ) external virtual override ensure(deadline) returns (uint amountA, uint amountB, uint liquidity) {
        (amountA, amountB) = _addLiquidity(tokenA, tokenB, amountADesired, amountBDesired, amountAMin, amountBMin);
        // 根据 Factory、tokenA、tokenB 离线计算 Pair 地址，避免额外外部调用。
        address pair = UniswapV2Library.pairFor(factory, tokenA, tokenB);
        // 用户必须预先 approve Router；Router 只把实际需要的 amountA 转入 Pair。
        TransferHelper.safeTransferFrom(tokenA, msg.sender, pair, amountA);
        // 转入匹配比例的 tokenB。
        TransferHelper.safeTransferFrom(tokenB, msg.sender, pair, amountB);
        // Pair 根据新增 balance-reserve 铸造 LP token。
        liquidity = IUniswapV2Pair(pair).mint(to);
    }
    /// @notice 添加 ERC20 token 与 ETH 的流动性。
    /// @dev ETH 会先包装成 WETH 再转入 Pair；若 msg.value 超过实际所需 ETH，会把多余 ETH 退回用户。
    /// @return amountToken 实际投入的 ERC20 token 数量。
    /// @return amountETH 实际投入并包装成 WETH 的 ETH 数量。
    /// @return liquidity 铸造给 to 的 LP token 数量。
    function addLiquidityETH(
        address token,
        uint amountTokenDesired,
        uint amountTokenMin,
        uint amountETHMin,
        address to,
        uint deadline
    ) external virtual override payable ensure(deadline) returns (uint amountToken, uint amountETH, uint liquidity) {
        (amountToken, amountETH) = _addLiquidity(
            token,
            WETH,
            amountTokenDesired,
            msg.value,
            amountTokenMin,
            amountETHMin
        );
        address pair = UniswapV2Library.pairFor(factory, token, WETH);
        // 把 ERC20 token 从用户转入 Pair。
        TransferHelper.safeTransferFrom(token, msg.sender, pair, amountToken);
        // 把实际使用的 ETH 包装成 WETH。
        IWETH(WETH).deposit{value: amountETH}();
        // WETH 转入 Pair，与上面的 token 一起形成新增流动性。
        assert(IWETH(WETH).transfer(pair, amountETH));
        liquidity = IUniswapV2Pair(pair).mint(to);
        // refund dust eth, if any
        // 退回没有用到的 ETH，避免 Router 留存用户资金。
        if (msg.value > amountETH) TransferHelper.safeTransferETH(msg.sender, msg.value - amountETH);
    }

    // **** REMOVE LIQUIDITY ****
    /// @notice 移除两个 ERC20 token 的流动性。
    /// @dev 用户先授权 Router 花费 LP；Router 把 LP 转到 Pair，Pair.burn 按份额赎回两种 token。
    /// @return amountA 实际收到的 tokenA 数量。
    /// @return amountB 实际收到的 tokenB 数量。
    function removeLiquidity(
        address tokenA,
        address tokenB,
        uint liquidity,
        uint amountAMin,
        uint amountBMin,
        address to,
        uint deadline
    ) public virtual override ensure(deadline) returns (uint amountA, uint amountB) {
        address pair = UniswapV2Library.pairFor(factory, tokenA, tokenB);
        // 把用户的 LP token 转给 Pair，Pair.burn 会销毁 Pair 自己持有的 LP。
        IUniswapV2Pair(pair).transferFrom(msg.sender, pair, liquidity); // send liquidity to pair
        // Pair 按 LP 占比赎回 token0/token1 到 to。
        (uint amount0, uint amount1) = IUniswapV2Pair(pair).burn(to);
        // 把 Pair 内部 token0/token1 顺序转换回用户传入的 tokenA/tokenB 顺序。
        (address token0,) = UniswapV2Library.sortTokens(tokenA, tokenB);
        (amountA, amountB) = tokenA == token0 ? (amount0, amount1) : (amount1, amount0);
        // 滑点保护：实际收到数量不能低于用户最小值。
        require(amountA >= amountAMin, 'UniswapV2Router: INSUFFICIENT_A_AMOUNT');
        require(amountB >= amountBMin, 'UniswapV2Router: INSUFFICIENT_B_AMOUNT');
    }
    /// @notice 移除 ERC20 token 与 ETH 的流动性。
    /// @dev 底层 Pair 实际是 token-WETH；Router 先收到 token 和 WETH，再把 WETH 解包为 ETH 转给用户。
    /// @return amountToken 实际收到的 ERC20 token 数量。
    /// @return amountETH 实际收到的 ETH 数量。
    function removeLiquidityETH(
        address token,
        uint liquidity,
        uint amountTokenMin,
        uint amountETHMin,
        address to,
        uint deadline
    ) public virtual override ensure(deadline) returns (uint amountToken, uint amountETH) {
        (amountToken, amountETH) = removeLiquidity(
            token,
            WETH,
            liquidity,
            amountTokenMin,
            amountETHMin,
            address(this),
            deadline
        );
        // token 直接转给用户。
        TransferHelper.safeTransfer(token, to, amountToken);
        // WETH 解包成原生 ETH。
        IWETH(WETH).withdraw(amountETH);
        // 把 ETH 转给用户。
        TransferHelper.safeTransferETH(to, amountETH);
    }
    /// @notice 使用 LP token 的 permit 签名授权后移除 ERC20-ERC20 流动性。
    /// @dev 用户无需提前发送 approve 交易；Router 先调用 Pair.permit，再执行 removeLiquidity。
    /// @return amountA 实际收到的 tokenA 数量。
    /// @return amountB 实际收到的 tokenB 数量。
    function removeLiquidityWithPermit(
        address tokenA,
        address tokenB,
        uint liquidity,
        uint amountAMin,
        uint amountBMin,
        address to,
        uint deadline,
        bool approveMax, uint8 v, bytes32 r, bytes32 s
    ) external virtual override returns (uint amountA, uint amountB) {
        address pair = UniswapV2Library.pairFor(factory, tokenA, tokenB);
        // approveMax 为 true 时授权无限额度，否则只授权本次 liquidity。
        uint value = approveMax ? uint(-1) : liquidity;
        // 用用户签名完成 LP token 授权。
        IUniswapV2Pair(pair).permit(msg.sender, address(this), value, deadline, v, r, s);
        (amountA, amountB) = removeLiquidity(tokenA, tokenB, liquidity, amountAMin, amountBMin, to, deadline);
    }
    /// @notice 使用 permit 签名授权后移除 ERC20-ETH 流动性。
    /// @dev 与 removeLiquidityETH 相同，但省去用户单独 approve LP token 的交易。
    /// @return amountToken 实际收到的 ERC20 token 数量。
    /// @return amountETH 实际收到的 ETH 数量。
    function removeLiquidityETHWithPermit(
        address token,
        uint liquidity,
        uint amountTokenMin,
        uint amountETHMin,
        address to,
        uint deadline,
        bool approveMax, uint8 v, bytes32 r, bytes32 s
    ) external virtual override returns (uint amountToken, uint amountETH) {
        address pair = UniswapV2Library.pairFor(factory, token, WETH);
        uint value = approveMax ? uint(-1) : liquidity;
        IUniswapV2Pair(pair).permit(msg.sender, address(this), value, deadline, v, r, s);
        (amountToken, amountETH) = removeLiquidityETH(token, liquidity, amountTokenMin, amountETHMin, to, deadline);
    }

    // **** REMOVE LIQUIDITY (supporting fee-on-transfer tokens) ****
    /// @notice 移除 ERC20-ETH 流动性，并兼容转账扣费 token。
    /// @dev 对 fee-on-transfer token，Pair.burn 赎回到 Router 后实际余额可能少于名义 amountToken；
    ///      因此 Router 直接把自己当前持有的该 token 全部转给用户。
    /// @return amountETH 实际收到的 ETH 数量。
    function removeLiquidityETHSupportingFeeOnTransferTokens(
        address token,
        uint liquidity,
        uint amountTokenMin,
        uint amountETHMin,
        address to,
        uint deadline
    ) public virtual override ensure(deadline) returns (uint amountETH) {
        (, amountETH) = removeLiquidity(
            token,
            WETH,
            liquidity,
            amountTokenMin,
            amountETHMin,
            address(this),
            deadline
        );
        // 对扣费 token，以 Router 实际收到的余额为准转给用户。
        TransferHelper.safeTransfer(token, to, IERC20(token).balanceOf(address(this)));
        IWETH(WETH).withdraw(amountETH);
        TransferHelper.safeTransferETH(to, amountETH);
    }
    /// @notice 使用 permit 授权后移除 ERC20-ETH 流动性，并兼容转账扣费 token。
    /// @dev 先通过 Pair.permit 授权 LP，再走 supporting fee-on-transfer 的移除逻辑。
    /// @return amountETH 实际收到的 ETH 数量。
    function removeLiquidityETHWithPermitSupportingFeeOnTransferTokens(
        address token,
        uint liquidity,
        uint amountTokenMin,
        uint amountETHMin,
        address to,
        uint deadline,
        bool approveMax, uint8 v, bytes32 r, bytes32 s
    ) external virtual override returns (uint amountETH) {
        address pair = UniswapV2Library.pairFor(factory, token, WETH);
        uint value = approveMax ? uint(-1) : liquidity;
        IUniswapV2Pair(pair).permit(msg.sender, address(this), value, deadline, v, r, s);
        amountETH = removeLiquidityETHSupportingFeeOnTransferTokens(
            token, liquidity, amountTokenMin, amountETHMin, to, deadline
        );
    }

    // **** SWAP ****
    // requires the initial amount to have already been sent to the first pair
    /// @notice 按预先计算好的 amounts 执行多跳 swap。
    /// @dev 调用前第一跳输入 token 必须已经转入第一个 Pair；
    ///      每一跳的输出会直接转给下一跳 Pair，最后一跳才转给最终接收者。
    /// @param amounts 每一跳路径节点对应的输入/输出数量。
    /// @param path token 兑换路径，例如 A -> WETH -> B。
    /// @param _to 最后一跳输出 token 的接收地址。
    function _swap(uint[] memory amounts, address[] memory path, address _to) internal virtual {
        for (uint i; i < path.length - 1; i++) {
            // 当前跳从 input 换到 output。
            (address input, address output) = (path[i], path[i + 1]);
            (address token0,) = UniswapV2Library.sortTokens(input, output);
            uint amountOut = amounts[i + 1];
            // Pair.swap 需要按 token0/token1 顺序指定 amount0Out/amount1Out。
            (uint amount0Out, uint amount1Out) = input == token0 ? (uint(0), amountOut) : (amountOut, uint(0));
            // 中间跳输出直接发给下一个 Pair，最后一跳输出发给用户指定地址。
            address to = i < path.length - 2 ? UniswapV2Library.pairFor(factory, output, path[i + 2]) : _to;
            IUniswapV2Pair(UniswapV2Library.pairFor(factory, input, output)).swap(
                amount0Out, amount1Out, to, new bytes(0)
            );
        }
    }
    /// @notice 用固定输入 token 数量兑换尽可能多的目标 token。
    /// @dev 使用 getAmountsOut 预先计算每跳输出，并要求最终输出不低于 amountOutMin。
    /// @return amounts path 中每个 token 节点对应的数量。
    function swapExactTokensForTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    ) external virtual override ensure(deadline) returns (uint[] memory amounts) {
        amounts = UniswapV2Library.getAmountsOut(factory, amountIn, path);
        require(amounts[amounts.length - 1] >= amountOutMin, 'UniswapV2Router: INSUFFICIENT_OUTPUT_AMOUNT');
        TransferHelper.safeTransferFrom(
            path[0], msg.sender, UniswapV2Library.pairFor(factory, path[0], path[1]), amounts[0]
        );
        _swap(amounts, path, to);
    }
    /// @notice 为获得固定输出 token 数量，花费不超过上限的输入 token。
    /// @dev 使用 getAmountsIn 反向计算所需输入，并要求第一跳输入不超过 amountInMax。
    /// @return amounts path 中每个 token 节点对应的数量。
    function swapTokensForExactTokens(
        uint amountOut,
        uint amountInMax,
        address[] calldata path,
        address to,
        uint deadline
    ) external virtual override ensure(deadline) returns (uint[] memory amounts) {
        amounts = UniswapV2Library.getAmountsIn(factory, amountOut, path);
        require(amounts[0] <= amountInMax, 'UniswapV2Router: EXCESSIVE_INPUT_AMOUNT');
        TransferHelper.safeTransferFrom(
            path[0], msg.sender, UniswapV2Library.pairFor(factory, path[0], path[1]), amounts[0]
        );
        _swap(amounts, path, to);
    }
    /// @notice 用固定 ETH 输入兑换尽可能多的目标 token。
    /// @dev path[0] 必须是 WETH；Router 将 msg.value 包装成 WETH 后转入第一跳 Pair。
    /// @return amounts path 中每个 token 节点对应的数量。
    function swapExactETHForTokens(uint amountOutMin, address[] calldata path, address to, uint deadline)
        external
        virtual
        override
        payable
        ensure(deadline)
        returns (uint[] memory amounts)
    {
        require(path[0] == WETH, 'UniswapV2Router: INVALID_PATH');
        amounts = UniswapV2Library.getAmountsOut(factory, msg.value, path);
        require(amounts[amounts.length - 1] >= amountOutMin, 'UniswapV2Router: INSUFFICIENT_OUTPUT_AMOUNT');
        IWETH(WETH).deposit{value: amounts[0]}();
        assert(IWETH(WETH).transfer(UniswapV2Library.pairFor(factory, path[0], path[1]), amounts[0]));
        _swap(amounts, path, to);
    }
    /// @notice 为获得固定 ETH 输出，花费不超过上限的输入 token。
    /// @dev path 最后一项必须是 WETH；Router 最后一跳先收到 WETH，再解包 ETH 转给用户。
    /// @return amounts path 中每个 token 节点对应的数量。
    function swapTokensForExactETH(uint amountOut, uint amountInMax, address[] calldata path, address to, uint deadline)
        external
        virtual
        override
        ensure(deadline)
        returns (uint[] memory amounts)
    {
        require(path[path.length - 1] == WETH, 'UniswapV2Router: INVALID_PATH');
        amounts = UniswapV2Library.getAmountsIn(factory, amountOut, path);
        require(amounts[0] <= amountInMax, 'UniswapV2Router: EXCESSIVE_INPUT_AMOUNT');
        TransferHelper.safeTransferFrom(
            path[0], msg.sender, UniswapV2Library.pairFor(factory, path[0], path[1]), amounts[0]
        );
        _swap(amounts, path, address(this));
        IWETH(WETH).withdraw(amounts[amounts.length - 1]);
        TransferHelper.safeTransferETH(to, amounts[amounts.length - 1]);
    }
    /// @notice 用固定输入 token 数量兑换尽可能多的 ETH。
    /// @dev path 最后一项必须是 WETH；最终 WETH 输出先到 Router，再解包为 ETH。
    /// @return amounts path 中每个 token 节点对应的数量。
    function swapExactTokensForETH(uint amountIn, uint amountOutMin, address[] calldata path, address to, uint deadline)
        external
        virtual
        override
        ensure(deadline)
        returns (uint[] memory amounts)
    {
        require(path[path.length - 1] == WETH, 'UniswapV2Router: INVALID_PATH');
        amounts = UniswapV2Library.getAmountsOut(factory, amountIn, path);
        require(amounts[amounts.length - 1] >= amountOutMin, 'UniswapV2Router: INSUFFICIENT_OUTPUT_AMOUNT');
        TransferHelper.safeTransferFrom(
            path[0], msg.sender, UniswapV2Library.pairFor(factory, path[0], path[1]), amounts[0]
        );
        _swap(amounts, path, address(this));
        IWETH(WETH).withdraw(amounts[amounts.length - 1]);
        TransferHelper.safeTransferETH(to, amounts[amounts.length - 1]);
    }
    /// @notice 为获得固定输出 token 数量，支付不超过 msg.value 的 ETH。
    /// @dev path[0] 必须是 WETH；多余 ETH 会退回 msg.sender。
    /// @return amounts path 中每个 token 节点对应的数量。
    function swapETHForExactTokens(uint amountOut, address[] calldata path, address to, uint deadline)
        external
        virtual
        override
        payable
        ensure(deadline)
        returns (uint[] memory amounts)
    {
        require(path[0] == WETH, 'UniswapV2Router: INVALID_PATH');
        amounts = UniswapV2Library.getAmountsIn(factory, amountOut, path);
        require(amounts[0] <= msg.value, 'UniswapV2Router: EXCESSIVE_INPUT_AMOUNT');
        IWETH(WETH).deposit{value: amounts[0]}();
        assert(IWETH(WETH).transfer(UniswapV2Library.pairFor(factory, path[0], path[1]), amounts[0]));
        _swap(amounts, path, to);
        // refund dust eth, if any
        // 退回未使用的 ETH。
        if (msg.value > amounts[0]) TransferHelper.safeTransferETH(msg.sender, msg.value - amounts[0]);
    }

    // **** SWAP (supporting fee-on-transfer tokens) ****
    // requires the initial amount to have already been sent to the first pair
    /// @notice 执行兼容转账扣费 token 的多跳 swap。
    /// @dev 不使用预先计算的 amounts 作为每跳输入，而是每一跳读取 Pair 实际收到的余额差；
    ///      这样即使 token 转账时扣费，也能根据真实 amountInput 计算输出。
    /// @param path token 兑换路径。
    /// @param _to 最后一跳输出接收地址。
    function _swapSupportingFeeOnTransferTokens(address[] memory path, address _to) internal virtual {
        for (uint i; i < path.length - 1; i++) {
            (address input, address output) = (path[i], path[i + 1]);
            (address token0,) = UniswapV2Library.sortTokens(input, output);
            IUniswapV2Pair pair = IUniswapV2Pair(UniswapV2Library.pairFor(factory, input, output));
            uint amountInput;
            uint amountOutput;
            { // scope to avoid stack too deep errors
            (uint reserve0, uint reserve1,) = pair.getReserves();
            (uint reserveInput, uint reserveOutput) = input == token0 ? (reserve0, reserve1) : (reserve1, reserve0);
            // 实际输入 = Pair 当前余额 - 记录 reserve，能反映转账扣费后的真实到账数量。
            amountInput = IERC20(input).balanceOf(address(pair)).sub(reserveInput);
            // 用真实输入按 0.3% 手续费公式计算输出。
            amountOutput = UniswapV2Library.getAmountOut(amountInput, reserveInput, reserveOutput);
            }
            (uint amount0Out, uint amount1Out) = input == token0 ? (uint(0), amountOutput) : (amountOutput, uint(0));
            address to = i < path.length - 2 ? UniswapV2Library.pairFor(factory, output, path[i + 2]) : _to;
            pair.swap(amount0Out, amount1Out, to, new bytes(0));
        }
    }
    /// @notice 用固定输入 token 兑换目标 token，并兼容转账扣费 token。
    /// @dev 通过比较最终接收者余额变化检查输出是否达到 amountOutMin。
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    ) external virtual override ensure(deadline) {
        TransferHelper.safeTransferFrom(
            path[0], msg.sender, UniswapV2Library.pairFor(factory, path[0], path[1]), amountIn
        );
        uint balanceBefore = IERC20(path[path.length - 1]).balanceOf(to);
        _swapSupportingFeeOnTransferTokens(path, to);
        require(
            IERC20(path[path.length - 1]).balanceOf(to).sub(balanceBefore) >= amountOutMin,
            'UniswapV2Router: INSUFFICIENT_OUTPUT_AMOUNT'
        );
    }
    /// @notice 用固定 ETH 输入兑换目标 token，并兼容转账扣费 token。
    /// @dev msg.value 全部包装为 WETH 进入第一跳，最终按接收者余额变化做滑点检查。
    function swapExactETHForTokensSupportingFeeOnTransferTokens(
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    )
        external
        virtual
        override
        payable
        ensure(deadline)
    {
        require(path[0] == WETH, 'UniswapV2Router: INVALID_PATH');
        uint amountIn = msg.value;
        IWETH(WETH).deposit{value: amountIn}();
        assert(IWETH(WETH).transfer(UniswapV2Library.pairFor(factory, path[0], path[1]), amountIn));
        uint balanceBefore = IERC20(path[path.length - 1]).balanceOf(to);
        _swapSupportingFeeOnTransferTokens(path, to);
        require(
            IERC20(path[path.length - 1]).balanceOf(to).sub(balanceBefore) >= amountOutMin,
            'UniswapV2Router: INSUFFICIENT_OUTPUT_AMOUNT'
        );
    }
    /// @notice 用固定输入 token 兑换 ETH，并兼容转账扣费 token。
    /// @dev 最后一跳输出 WETH 到 Router，Router 以实际 WETH 余额为准解包并转出 ETH。
    function swapExactTokensForETHSupportingFeeOnTransferTokens(
        uint amountIn,
        uint amountOutMin,
        address[] calldata path,
        address to,
        uint deadline
    )
        external
        virtual
        override
        ensure(deadline)
    {
        require(path[path.length - 1] == WETH, 'UniswapV2Router: INVALID_PATH');
        TransferHelper.safeTransferFrom(
            path[0], msg.sender, UniswapV2Library.pairFor(factory, path[0], path[1]), amountIn
        );
        _swapSupportingFeeOnTransferTokens(path, address(this));
        uint amountOut = IERC20(WETH).balanceOf(address(this));
        require(amountOut >= amountOutMin, 'UniswapV2Router: INSUFFICIENT_OUTPUT_AMOUNT');
        IWETH(WETH).withdraw(amountOut);
        TransferHelper.safeTransferETH(to, amountOut);
    }

    // **** LIBRARY FUNCTIONS ****
    /// @notice 根据池子比例报价等值的另一种资产数量。
    /// @dev 直接代理 UniswapV2Library.quote，常用于添加流动性时保持当前价格比例。
    function quote(uint amountA, uint reserveA, uint reserveB) public pure virtual override returns (uint amountB) {
        return UniswapV2Library.quote(amountA, reserveA, reserveB);
    }

    /// @notice 给定输入数量和储备，计算扣除 0.3% 手续费后的最大输出数量。
    /// @dev 公式来自恒定乘积 x*y=k：amountInWithFee=amountIn*997。
    function getAmountOut(uint amountIn, uint reserveIn, uint reserveOut)
        public
        pure
        virtual
        override
        returns (uint amountOut)
    {
        return UniswapV2Library.getAmountOut(amountIn, reserveIn, reserveOut);
    }

    /// @notice 给定目标输出数量和储备，反推至少需要输入多少 token。
    /// @dev 结果会向上取整 1，确保输入足够覆盖目标输出。
    function getAmountIn(uint amountOut, uint reserveIn, uint reserveOut)
        public
        pure
        virtual
        override
        returns (uint amountIn)
    {
        return UniswapV2Library.getAmountIn(amountOut, reserveIn, reserveOut);
    }

    /// @notice 沿 path 正向计算固定输入在多跳 swap 中每一跳的输出。
    /// @dev 读取每个 Pair 的 reserve 并逐跳调用 getAmountOut。
    function getAmountsOut(uint amountIn, address[] memory path)
        public
        view
        virtual
        override
        returns (uint[] memory amounts)
    {
        return UniswapV2Library.getAmountsOut(factory, amountIn, path);
    }

    /// @notice 沿 path 反向计算固定最终输出所需的每一跳输入。
    /// @dev 从最后一个 token 开始逐跳调用 getAmountIn，反推第一跳输入。
    function getAmountsIn(uint amountOut, address[] memory path)
        public
        view
        virtual
        override
        returns (uint[] memory amounts)
    {
        return UniswapV2Library.getAmountsIn(factory, amountOut, path);
    }
}
