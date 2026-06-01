pragma solidity =0.5.16;

import './interfaces/IUniswapV2Pair.sol';
import './UniswapV2ERC20.sol';
import './libraries/Math.sol';
import './libraries/UQ112x112.sol';
import './interfaces/IERC20.sol';
import './interfaces/IUniswapV2Factory.sol';
import './interfaces/IUniswapV2Callee.sol';

// Pair 是 Uniswap V2 的核心池子：保存两种 token 的储备、发行 LP token，并执行 mint/burn/swap。
contract UniswapV2Pair is IUniswapV2Pair, UniswapV2ERC20 {
    // SafeMath 防止 uint 溢出或下溢。
    using SafeMath  for uint;
    // UQ112x112 用于把 reserve 比值编码为二进制定点数，服务于价格累计预言机。
    using UQ112x112 for uint224;

    // 首次添加流动性时永久锁定的最小 LP 数量，避免初始 LP 被完全烧尽导致份额计算异常。
    uint public constant MINIMUM_LIQUIDITY = 10**3;
    // ERC20 transfer(address,uint256) 的函数选择器，用于低级 call 兼容非标准 ERC20。
    bytes4 private constant SELECTOR = bytes4(keccak256(bytes('transfer(address,uint256)')));

    // 创建本 Pair 的 Factory 地址。
    address public factory;
    // 按地址排序后的第一个 token。
    address public token0;
    // 按地址排序后的第二个 token。
    address public token1;

    // reserve0/reserve1/blockTimestampLast 打包在一个存储槽里，节省 gas。
    // reserve 表示上一次同步后的池内 token 储备，而不是实时 balance。
    uint112 private reserve0;           // uses single storage slot, accessible via getReserves
    uint112 private reserve1;           // uses single storage slot, accessible via getReserves
    // 上一次更新 reserve 的区块时间戳，截断为 uint32 以便和 reserve 一起打包。
    uint32  private blockTimestampLast; // uses single storage slot, accessible via getReserves

    // token0 的累计价格：每次 _update 时累加 price(token0)=reserve1/reserve0 乘以经过时间。
    uint public price0CumulativeLast;
    // token1 的累计价格：每次 _update 时累加 price(token1)=reserve0/reserve1 乘以经过时间。
    uint public price1CumulativeLast;
    // 上一次流动性事件后的 reserve0 * reserve1，用于协议手续费按 sqrt(k) 增长铸造。
    uint public kLast; // reserve0 * reserve1, as of immediately after the most recent liquidity event

    // 简单重入锁：1 表示未锁定，0 表示函数执行中。
    uint private unlocked = 1;
    modifier lock() {
        // 防止 mint/burn/swap/skim/sync 被重入。
        require(unlocked == 1, 'UniswapV2: LOCKED');
        unlocked = 0;
        _;
        unlocked = 1;
    }

    /// @notice 查询 Pair 当前记录的两种 token 储备和最后更新时间。
    /// @dev reserve 是上次 _update 后记录的值，可能与实时 balance 短暂不同；
    ///      路由报价、价格预言机和外部集成都以该接口作为池子状态入口。
    /// @return _reserve0 token0 的记录储备。
    /// @return _reserve1 token1 的记录储备。
    /// @return _blockTimestampLast 上次更新 reserve 的 uint32 时间戳。
    function getReserves() public view returns (uint112 _reserve0, uint112 _reserve1, uint32 _blockTimestampLast) {
        // 返回当前记录的储备和最后更新时间；外部报价和路由依赖这个接口。
        _reserve0 = reserve0;
        _reserve1 = reserve1;
        _blockTimestampLast = blockTimestampLast;
    }

    /// @notice 安全转出某个 ERC20 token。
    /// @dev 兼容两类 ERC20：标准返回 bool 的 token，以及不返回数据但成功执行的 token。
    /// @param token 要转出的 ERC20 token 地址。
    /// @param to 接收地址。
    /// @param value 转出数量。
    function _safeTransfer(address token, address to, uint value) private {
        // 用低级 call 调用 token.transfer(to,value)，兼容不返回 bool 的老 ERC20。
        (bool success, bytes memory data) = token.call(abi.encodeWithSelector(SELECTOR, to, value));
        // 调用必须成功；如果有返回值，则返回值必须解码为 true。
        require(success && (data.length == 0 || abi.decode(data, (bool))), 'UniswapV2: TRANSFER_FAILED');
    }

    // 添加流动性事件：记录调用者和实际注入的两种 token 数量。
    event Mint(address indexed sender, uint amount0, uint amount1);
    // 移除流动性事件：记录调用者、赎回数量和接收地址。
    event Burn(address indexed sender, uint amount0, uint amount1, address indexed to);
    // 交换事件：amountIn 是实际输入，amountOut 是乐观转出的输出。
    event Swap(
        address indexed sender,
        uint amount0In,
        uint amount1In,
        uint amount0Out,
        uint amount1Out,
        address indexed to
    );
    // reserve 同步事件：每次 _update 后发出。
    event Sync(uint112 reserve0, uint112 reserve1);

    constructor() public {
        // Pair 只能由 Factory 部署，构造时记录部署者作为 factory。
        factory = msg.sender;
    }

    // called once by the factory at time of deployment
    /// @notice 初始化 Pair 管理的两个 token。
    /// @dev 只能由 Factory 在 CREATE2 部署后调用一次；Pair 构造函数不能直接接收参数，
    ///      因为 Factory 需要固定 creationCode 来计算确定性的 Pair 地址。
    /// @param _token0 排序后的第一个 token 地址。
    /// @param _token1 排序后的第二个 token 地址。
    function initialize(address _token0, address _token1) external {
        // 只允许 Factory 初始化，防止任意地址篡改 token0/token1。
        require(msg.sender == factory, 'UniswapV2: FORBIDDEN'); // sufficient check
        // 设置本 Pair 管理的两个 token。
        token0 = _token0;
        token1 = _token1;
    }

    // update reserves and, on the first call per block, price accumulators
    /// @notice 用最新余额更新 reserve，并推进价格累计器。
    /// @dev 这是 TWAP 预言机的核心：每次状态变化时，把上一个时间段的价格乘以持续秒数累加。
    ///      价格使用旧 reserve 计算，代表从上次更新到本次更新之前这段时间的池内价格。
    /// @param balance0 当前 Pair 实际持有的 token0 数量。
    /// @param balance1 当前 Pair 实际持有的 token1 数量。
    /// @param _reserve0 更新前记录的 token0 储备。
    /// @param _reserve1 更新前记录的 token1 储备。
    function _update(uint balance0, uint balance1, uint112 _reserve0, uint112 _reserve1) private {
        // reserve 使用 uint112 存储，实时余额不能超过 uint112 最大值。
        require(balance0 <= uint112(-1) && balance1 <= uint112(-1), 'UniswapV2: OVERFLOW');
        // 只保留低 32 位时间戳，允许未来自然溢出。
        uint32 blockTimestamp = uint32(block.timestamp % 2**32);
        // uint32 减法故意允许溢出：时间戳回绕时仍可得到模 2**32 的时间差。
        uint32 timeElapsed = blockTimestamp - blockTimestampLast; // overflow is desired
        // 同一个区块内 timeElapsed 为 0，不重复累计；储备为 0 时价格无意义，也不累计。
        if (timeElapsed > 0 && _reserve0 != 0 && _reserve1 != 0) {
            // * never overflows, and + overflow is desired
            // price0 = reserve1 / reserve0，表示 1 个 token0 值多少 token1；乘以经过秒数累计为 TWAP 原始数据。
            price0CumulativeLast += uint(UQ112x112.encode(_reserve1).uqdiv(_reserve0)) * timeElapsed;
            // price1 = reserve0 / reserve1，表示 1 个 token1 值多少 token0；同样按时间累计。
            price1CumulativeLast += uint(UQ112x112.encode(_reserve0).uqdiv(_reserve1)) * timeElapsed;
        }
        // 用最新 token balance 覆盖 reserve，完成状态同步。
        reserve0 = uint112(balance0);
        reserve1 = uint112(balance1);
        // 记录本次同步时间。
        blockTimestampLast = blockTimestamp;
        // 通知外部 reserve 已更新。
        emit Sync(reserve0, reserve1);
    }

    // if fee is on, mint liquidity equivalent to 1/6th of the growth in sqrt(k)
    /// @notice 在协议手续费开启时，根据 sqrt(k) 的增长给 feeTo 铸造 LP token。
    /// @dev 用户交易的 0.3% 手续费会留在池子里，使 reserve0*reserve1 增长；
    ///      协议手续费不是每笔 swap 直接收走 token，而是在 mint/burn 时按 sqrt(k) 增长补铸 LP。
    /// @param _reserve0 当前流动性事件开始前的 token0 储备。
    /// @param _reserve1 当前流动性事件开始前的 token1 储备。
    /// @return feeOn 协议手续费是否处于开启状态。
    function _mintFee(uint112 _reserve0, uint112 _reserve1) private returns (bool feeOn) {
        // 从 Factory 读取协议手续费接收地址。
        address feeTo = IUniswapV2Factory(factory).feeTo();
        // feeTo 非 0 地址表示协议手续费开启。
        feeOn = feeTo != address(0);
        // 读取上一次流动性事件后的 k，缓存到内存节省 gas。
        uint _kLast = kLast; // gas savings
        if (feeOn) {
            // kLast 为 0 表示尚无可比较的历史 k，不铸造协议手续费。
            if (_kLast != 0) {
                // rootK 是当前 sqrt(reserve0 * reserve1)，衡量池子规模。
                uint rootK = Math.sqrt(uint(_reserve0).mul(_reserve1));
                // rootKLast 是上次流动性事件后的 sqrt(kLast)。
                uint rootKLast = Math.sqrt(_kLast);
                // 只有 k 增长时才说明手续费留在池中、LP 总权益增长。
                if (rootK > rootKLast) {
                    // 协议手续费公式：向 feeTo 铸造约等于 sqrt(k) 增量 1/6 的 LP token。
                    uint numerator = totalSupply.mul(rootK.sub(rootKLast));
                    // denominator = rootK * 5 + rootKLast，是 Uniswap V2 推导出的 1/6 分成公式。
                    uint denominator = rootK.mul(5).add(rootKLast);
                    // 新铸造的 LP 数量，代表协议从 LP 手续费增长中抽取的份额。
                    uint liquidity = numerator / denominator;
                    // 增量太小时向下取整为 0，则不铸造。
                    if (liquidity > 0) _mint(feeTo, liquidity);
                }
            }
        } else if (_kLast != 0) {
            // 关闭协议手续费时清空 kLast，避免下次开启时追溯旧增长。
            kLast = 0;
        }
    }

    // this low-level function should be called from a contract which performs important safety checks
    /// @notice 铸造 LP token，代表用户新增的流动性份额。
    /// @dev 调用前必须已经把 token0/token1 转入 Pair；本函数通过 balance-reserve 计算实际注入数量。
    ///      首次流动性按 sqrt(amount0*amount1) 铸造，后续流动性按两侧相对 reserve 的较小比例铸造。
    /// @param to 接收新铸造 LP token 的地址。
    /// @return liquidity 本次铸造的 LP token 数量。
    function mint(address to) external lock returns (uint liquidity) {
        // 读取旧 reserve，用于计算本次新增 token 数量。
        (uint112 _reserve0, uint112 _reserve1,) = getReserves(); // gas savings
        // 读取 Pair 当前实际持有的 token0 数量。
        uint balance0 = IERC20(token0).balanceOf(address(this));
        // 读取 Pair 当前实际持有的 token1 数量。
        uint balance1 = IERC20(token1).balanceOf(address(this));
        // 本次新增 token0 = 当前余额 - 旧 reserve。
        uint amount0 = balance0.sub(_reserve0);
        // 本次新增 token1 = 当前余额 - 旧 reserve。
        uint amount1 = balance1.sub(_reserve1);

        // 在用户铸造 LP 前，先根据历史 k 增长给协议铸造手续费 LP。
        bool feeOn = _mintFee(_reserve0, _reserve1);
        // 缓存总供应量；_mintFee 可能已经改变 totalSupply，所以必须在它之后读取。
        uint _totalSupply = totalSupply; // gas savings, must be defined here since totalSupply can update in _mintFee
        if (_totalSupply == 0) {
            // 首次添加流动性：LP 数量等于几何平均数 sqrt(amount0 * amount1)，体现两侧资产共同定价。
            liquidity = Math.sqrt(amount0.mul(amount1)).sub(MINIMUM_LIQUIDITY);
           // 永久锁定最小 LP 到 0 地址，防止首个 LP 完全撤出并操纵份额精度。
           _mint(address(0), MINIMUM_LIQUIDITY); // permanently lock the first MINIMUM_LIQUIDITY tokens
        } else {
            // 后续添加流动性：按两种 token 相对现有 reserve 的比例计算 LP，取较小值保证不稀释老 LP。
            liquidity = Math.min(amount0.mul(_totalSupply) / _reserve0, amount1.mul(_totalSupply) / _reserve1);
        }
        // 新增流动性过小会向下取整为 0，直接回滚。
        require(liquidity > 0, 'UniswapV2: INSUFFICIENT_LIQUIDITY_MINTED');
        // 给接收者铸造代表池子份额的 LP token。
        _mint(to, liquidity);

        // 用最新余额更新 reserve，并在必要时累计价格。
        _update(balance0, balance1, _reserve0, _reserve1);
        // 若协议手续费开启，记录本次流动性事件后的 k。
        if (feeOn) kLast = uint(reserve0).mul(reserve1); // reserve0 and reserve1 are up-to-date
        // 发出添加流动性事件。
        emit Mint(msg.sender, amount0, amount1);
    }

    // this low-level function should be called from a contract which performs important safety checks
    /// @notice 销毁 Pair 持有的 LP token，并按份额赎回两种底层 token。
    /// @dev 调用前通常由 Router/用户先把 LP token 转入 Pair；
    ///      本函数按 liquidity/totalSupply 计算 token0/token1 赎回量，转给 to，然后更新 reserve。
    /// @param to 接收赎回 token0/token1 的地址。
    /// @return amount0 赎回的 token0 数量。
    /// @return amount1 赎回的 token1 数量。
    function burn(address to) external lock returns (uint amount0, uint amount1) {
        // 读取旧 reserve，用于后续 _update 和价格累计。
        (uint112 _reserve0, uint112 _reserve1,) = getReserves(); // gas savings
        // 缓存 token0 地址，节省 gas 并避免多次读存储。
        address _token0 = token0;                                // gas savings
        // 缓存 token1 地址。
        address _token1 = token1;                                // gas savings
        // 当前 Pair 实际持有的 token0。
        uint balance0 = IERC20(_token0).balanceOf(address(this));
        // 当前 Pair 实际持有的 token1。
        uint balance1 = IERC20(_token1).balanceOf(address(this));
        // Router/用户会先把要销毁的 LP token 转到 Pair，本函数销毁 Pair 自己持有的 LP。
        uint liquidity = balanceOf[address(this)];

        // 先铸造协议手续费 LP，确保 totalSupply 包含协议应得份额。
        bool feeOn = _mintFee(_reserve0, _reserve1);
        // _mintFee 可能改变 totalSupply，所以这里重新读取。
        uint _totalSupply = totalSupply; // gas savings, must be defined here since totalSupply can update in _mintFee
        // 按 liquidity / totalSupply 的份额赎回 token0；用 balance 而不是 reserve 可包含额外转入的 token。
        amount0 = liquidity.mul(balance0) / _totalSupply; // using balances ensures pro-rata distribution
        // 按同一份额赎回 token1。
        amount1 = liquidity.mul(balance1) / _totalSupply; // using balances ensures pro-rata distribution
        // 赎回任一侧为 0 都说明销毁数量太小，回滚。
        require(amount0 > 0 && amount1 > 0, 'UniswapV2: INSUFFICIENT_LIQUIDITY_BURNED');
        // 销毁 Pair 持有的 LP token。
        _burn(address(this), liquidity);
        // 把赎回的 token0 转给接收者。
        _safeTransfer(_token0, to, amount0);
        // 把赎回的 token1 转给接收者。
        _safeTransfer(_token1, to, amount1);
        // 转账后重新读取余额，用于更新 reserve。
        balance0 = IERC20(_token0).balanceOf(address(this));
        balance1 = IERC20(_token1).balanceOf(address(this));

        // 同步最新 reserve，并累计本次更新前时间段的价格。
        _update(balance0, balance1, _reserve0, _reserve1);
        // 若协议手续费开启，记录流动性事件后的新 k。
        if (feeOn) kLast = uint(reserve0).mul(reserve1); // reserve0 and reserve1 are up-to-date
        // 发出移除流动性事件。
        emit Burn(msg.sender, amount0, amount1, to);
    }

    // this low-level function should be called from a contract which performs important safety checks
    /// @notice 执行 token0/token1 交换，并用恒定乘积公式校验交易有效性。
    /// @dev Pair 会先乐观转出 amountOut，再根据最终余额反推 amountIn；
    ///      手续费通过 adjusted balance 实现：输入部分只按 997/1000 计入 x*y=k 校验。
    ///      data 非空时会回调 to.uniswapV2Call，可实现闪电兑换。
    /// @param amount0Out 希望从池子转出的 token0 数量，可为 0。
    /// @param amount1Out 希望从池子转出的 token1 数量，可为 0。
    /// @param to 输出 token 的接收地址；data 非空时也是回调合约地址。
    /// @param data 闪电兑换回调数据；为空则不回调。
    function swap(uint amount0Out, uint amount1Out, address to, bytes calldata data) external lock {
        // 至少要输出一种 token。
        require(amount0Out > 0 || amount1Out > 0, 'UniswapV2: INSUFFICIENT_OUTPUT_AMOUNT');
        // 读取交换前 reserve，作为恒定乘积校验基准。
        (uint112 _reserve0, uint112 _reserve1,) = getReserves(); // gas savings
        // 输出数量必须小于当前储备，不能把某一侧池子掏空。
        require(amount0Out < _reserve0 && amount1Out < _reserve1, 'UniswapV2: INSUFFICIENT_LIQUIDITY');

        // 下面两个变量稍后记录交换和回调完成后的实际余额。
        uint balance0;
        uint balance1;
        { // scope for _token{0,1}, avoids stack too deep errors
        // 用局部变量缓存 token 地址，减少栈压力和存储读取。
        address _token0 = token0;
        address _token1 = token1;
        // 输出地址不能是 token 合约本身，避免转账到 token 合约造成异常场景。
        require(to != _token0 && to != _token1, 'UniswapV2: INVALID_TO');
        // 先乐观转出 token0；调用者必须在函数结束前补足输入。
        if (amount0Out > 0) _safeTransfer(_token0, to, amount0Out); // optimistically transfer tokens
        // 先乐观转出 token1；这是支持闪电兑换的关键。
        if (amount1Out > 0) _safeTransfer(_token1, to, amount1Out); // optimistically transfer tokens
        // data 非空时触发回调，接收者可在回调中使用输出资产并归还输入资产。
        if (data.length > 0) IUniswapV2Callee(to).uniswapV2Call(msg.sender, amount0Out, amount1Out, data);
        // 回调后读取 token0 实际余额，用于推导真实输入量。
        balance0 = IERC20(_token0).balanceOf(address(this));
        // 回调后读取 token1 实际余额。
        balance1 = IERC20(_token1).balanceOf(address(this));
        }
        // 实际 token0 输入 = 当前余额 - (旧 reserve - token0 输出)；若没有多出来则为 0。
        uint amount0In = balance0 > _reserve0 - amount0Out ? balance0 - (_reserve0 - amount0Out) : 0;
        // 实际 token1 输入 = 当前余额 - (旧 reserve - token1 输出)；支持单边输入或双边输入。
        uint amount1In = balance1 > _reserve1 - amount1Out ? balance1 - (_reserve1 - amount1Out) : 0;
        // 至少必须有一种 token 被输入，否则只是无偿取走资产。
        require(amount0In > 0 || amount1In > 0, 'UniswapV2: INSUFFICIENT_INPUT_AMOUNT');
        { // scope for reserve{0,1}Adjusted, avoids stack too deep errors
        // 0.3% 手续费实现：把余额放大 1000 倍，再对输入部分扣 3；等价于只把 99.7% 输入计入恒定乘积。
        uint balance0Adjusted = balance0.mul(1000).sub(amount0In.mul(3));
        // 对 token1 输入同样扣除 0.3% 手续费；未输入的一侧不会被扣。
        uint balance1Adjusted = balance1.mul(1000).sub(amount1In.mul(3));
        // 恒定乘积 x*y=k 的核心校验：
        // 扣费后的新余额乘积必须 >= 旧 reserve 乘积。
        // 两边都乘 1000**2 是为了和上面放大的 adjusted balance 处于同一精度。
        require(balance0Adjusted.mul(balance1Adjusted) >= uint(_reserve0).mul(_reserve1).mul(1000**2), 'UniswapV2: K');
        }

        // 交换通过后，用真实余额更新 reserve，并推进价格累计。
        _update(balance0, balance1, _reserve0, _reserve1);
        // 发出交换事件，记录推导出的输入量和用户指定的输出量。
        emit Swap(msg.sender, amount0In, amount1In, amount0Out, amount1Out, to);
    }

    // force balances to match reserves
    /// @notice 把 Pair 当前余额中超过 reserve 的多余 token 转给指定地址。
    /// @dev 不更新 reserve，只处理别人直接转入 Pair 导致的“余额大于储备”部分；
    ///      常用于取走意外转入或因特殊 token 行为产生的冗余余额。
    /// @param to 接收多余 token 的地址。
    function skim(address to) external lock {
        // 缓存 token 地址。
        address _token0 = token0; // gas savings
        address _token1 = token1; // gas savings
        // 把 token0 当前余额超出 reserve0 的部分转走，使余额不高于 reserve。
        _safeTransfer(_token0, to, IERC20(_token0).balanceOf(address(this)).sub(reserve0));
        // 把 token1 当前余额超出 reserve1 的部分转走。
        _safeTransfer(_token1, to, IERC20(_token1).balanceOf(address(this)).sub(reserve1));
    }

    // force reserves to match balances
    /// @notice 强制把 reserve 同步为 Pair 当前实际余额。
    /// @dev 会调用 _update，因此也会推进价格累计器；常用于外部转账、通缩 token 等导致 balance 与 reserve 偏离后校正状态。
    function sync() external lock {
        // 直接把 reserve 同步为当前实际余额，常用于处理通缩 token 或外部强制转账后的状态修正。
        _update(IERC20(token0).balanceOf(address(this)), IERC20(token1).balanceOf(address(this)), reserve0, reserve1);
    }
}
