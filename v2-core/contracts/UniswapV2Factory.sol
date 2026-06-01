pragma solidity =0.5.16;

import './interfaces/IUniswapV2Factory.sol';
import './UniswapV2Pair.sol';

// Factory 负责创建并登记每一组 token 的 Pair 合约。
contract UniswapV2Factory is IUniswapV2Factory {
    // feeTo 接收协议手续费；为 0 地址时表示协议手续费关闭。
    address public feeTo;
    // feeToSetter 是唯一能修改 feeTo 和 feeToSetter 的治理地址。
    address public feeToSetter;

    // getPair[tokenA][tokenB] 查询两个 token 对应的 Pair 地址，两个方向都会登记。
    mapping(address => mapping(address => address)) public getPair;
    // allPairs 保存所有已经创建的 Pair，便于链下或其他合约枚举。
    address[] public allPairs;

    // 创建 Pair 时记录 token0、token1、Pair 地址以及 Pair 总数。
    event PairCreated(address indexed token0, address indexed token1, address pair, uint);

    /// @notice 部署 Factory，并指定初始手续费治理地址。
    /// @dev Factory 本身不保存交易资产，只负责 Pair 的创建、索引和协议手续费地址配置。
    /// @param _feeToSetter 有权限调用 setFeeTo 和 setFeeToSetter 的地址。
    constructor(address _feeToSetter) public {
        // 部署时指定手续费治理地址。
        feeToSetter = _feeToSetter;
    }

    /// @notice 查询已经创建的 Pair 总数量。
    /// @dev 返回 allPairs 数组长度，常用于链下分页枚举所有交易对。
    /// @return Pair 合约数量。
    function allPairsLength() external view returns (uint) {
        // 返回已创建 Pair 的数量。
        return allPairs.length;
    }

    /// @notice 为两种 ERC20 token 创建唯一的 Pair 合约。
    /// @dev 会先按地址排序得到 token0/token1，再用 CREATE2 部署，因此同一组 token 的 Pair 地址确定且唯一。
    ///      本函数只负责创建 Pair，不会转入任何流动性；流动性由 Pair.mint 完成。
    /// @param tokenA 用户传入的第一个 token 地址，顺序不限。
    /// @param tokenB 用户传入的第二个 token 地址，顺序不限。
    /// @return pair 新创建的 Pair 合约地址。
    function createPair(address tokenA, address tokenB) external returns (address pair) {
        // 同一个 token 不能和自己组成交易对。
        require(tokenA != tokenB, 'UniswapV2: IDENTICAL_ADDRESSES');
        // 按地址大小排序，保证 (A,B) 和 (B,A) 得到同一个 token0/token1 顺序。
        (address token0, address token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        // token0 不允许是 0 地址；排序后 token0 非 0 时 token1 也必然非 0。
        require(token0 != address(0), 'UniswapV2: ZERO_ADDRESS');
        // 只检查正向映射即可，因为创建成功后会同时写入反向映射。
        require(getPair[token0][token1] == address(0), 'UniswapV2: PAIR_EXISTS'); // single check is sufficient
        // 取 Pair 合约的创建字节码，下面用 CREATE2 部署。
        bytes memory bytecode = type(UniswapV2Pair).creationCode;
        // salt 只由排序后的 token0/token1 决定，因此 Pair 地址可预先计算。
        bytes32 salt = keccak256(abi.encodePacked(token0, token1));
        assembly {
            // CREATE2(value=0, codeStart, codeSize, salt) 部署 Pair，并把地址写入 pair。
            pair := create2(0, add(bytecode, 32), mload(bytecode), salt)
        }
        // Pair 构造函数不能带 token 参数，因此部署后由 Factory 初始化一次。
        IUniswapV2Pair(pair).initialize(token0, token1);
        // 登记正向查询：token0 -> token1。
        getPair[token0][token1] = pair;
        // 登记反向查询：token1 -> token0，方便外部用任意顺序查询。
        getPair[token1][token0] = pair; // populate mapping in the reverse direction
        // 加入全量 Pair 列表。
        allPairs.push(pair);
        // 事件中的最后一个参数是创建后的 Pair 总数。
        emit PairCreated(token0, token1, pair, allPairs.length);
    }

    /// @notice 设置协议手续费接收地址。
    /// @dev 只有 feeToSetter 可以调用；设置为 0 地址表示关闭协议手续费。
    ///      Pair 会在 mint/burn 时读取 feeTo，并通过 _mintFee 决定是否给该地址铸造 LP token。
    /// @param _feeTo 新的协议手续费接收地址。
    function setFeeTo(address _feeTo) external {
        // 只有当前 feeToSetter 能设置协议手续费接收地址。
        require(msg.sender == feeToSetter, 'UniswapV2: FORBIDDEN');
        feeTo = _feeTo;
    }

    /// @notice 移交协议手续费配置权限。
    /// @dev 只有当前 feeToSetter 可以调用；移交后旧地址不再能修改 feeTo。
    /// @param _feeToSetter 新的手续费治理地址。
    function setFeeToSetter(address _feeToSetter) external {
        // 只有当前 feeToSetter 能移交治理权限。
        require(msg.sender == feeToSetter, 'UniswapV2: FORBIDDEN');
        feeToSetter = _feeToSetter;
    }
}
