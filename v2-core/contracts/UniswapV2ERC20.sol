pragma solidity =0.5.16;

import './interfaces/IUniswapV2ERC20.sol';
import './libraries/SafeMath.sol';

// Pair 合约继承的 ERC20 实现；每个 Pair 发行自己的 LP token。
contract UniswapV2ERC20 is IUniswapV2ERC20 {
    // SafeMath 用于防止 uint 加减乘除溢出或下溢。
    using SafeMath for uint;

    // LP token 的固定名称。
    string public constant name = 'Uniswap V2';
    // LP token 的固定符号。
    string public constant symbol = 'UNI-V2';
    // LP token 使用 18 位小数，和常见 ERC20 保持一致。
    uint8 public constant decimals = 18;
    // 当前 LP token 总供应量。
    uint  public totalSupply;
    // 每个地址持有的 LP token 数量。
    mapping(address => uint) public balanceOf;
    // allowance[owner][spender] 记录 spender 可代 owner 花费的 LP token 数量。
    mapping(address => mapping(address => uint)) public allowance;

    // EIP-712 域分隔符，防止签名跨合约或跨链重放。
    bytes32 public DOMAIN_SEPARATOR;
    // keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    // permit 的结构体类型哈希，用于构造 EIP-712 typed data 摘要。
    bytes32 public constant PERMIT_TYPEHASH = 0x6e71edae12b1b97f4d1f60370fef10105fa2faae0126114a169c64845d6126c9;
    // 每个 owner 的签名序号；每次 permit 成功都会递增，防止同一签名重复使用。
    mapping(address => uint) public nonces;

    // 授权事件，符合 ERC20 标准。
    event Approval(address indexed owner, address indexed spender, uint value);
    // 转账事件，铸造时 from 为 0 地址，销毁时 to 为 0 地址。
    event Transfer(address indexed from, address indexed to, uint value);

    /// @notice 初始化 LP token 的 EIP-712 签名域。
    /// @dev 每个 Pair 都继承本合约，因此 DOMAIN_SEPARATOR 会绑定到具体 Pair 合约地址和当前链 ID。
    constructor() public {
        // 读取当前链 ID，用于把签名绑定到具体链。
        uint chainId;
        assembly {
            chainId := chainid
        }
        // 构造 EIP-712 domain separator：name/version/chainId/verifyingContract。
        DOMAIN_SEPARATOR = keccak256(
            abi.encode(
                keccak256('EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)'),
                keccak256(bytes(name)),
                keccak256(bytes('1')),
                chainId,
                address(this)
            )
        );
    }

    /// @notice 内部铸造 LP token。
    /// @dev 由 Pair.mint 或 Pair._mintFee 调用；铸造 LP 代表新增池子份额或协议手续费份额。
    /// @param to 接收新 LP token 的地址。
    /// @param value 铸造的 LP token 数量。
    function _mint(address to, uint value) internal {
        // 铸造 LP token：总供应量增加。
        totalSupply = totalSupply.add(value);
        // 接收者余额增加。
        balanceOf[to] = balanceOf[to].add(value);
        // ERC20 约定用 from=0 地址表示铸造。
        emit Transfer(address(0), to, value);
    }

    /// @notice 内部销毁 LP token。
    /// @dev 由 Pair.burn 调用；销毁 LP 后用户按份额赎回 Pair 中的两种 token。
    /// @param from 被销毁 LP token 的持有地址。
    /// @param value 销毁的 LP token 数量。
    function _burn(address from, uint value) internal {
        // 销毁 LP token：先扣除持有者余额。
        balanceOf[from] = balanceOf[from].sub(value);
        // 再减少总供应量。
        totalSupply = totalSupply.sub(value);
        // ERC20 约定用 to=0 地址表示销毁。
        emit Transfer(from, address(0), value);
    }

    /// @notice 内部设置 ERC20 授权额度。
    /// @dev approve 和 permit 最终都会调用这里写入 allowance。
    /// @param owner LP token 所有者。
    /// @param spender 被授权花费 LP token 的地址。
    /// @param value 授权额度。
    function _approve(address owner, address spender, uint value) private {
        // 设置 spender 可代表 owner 使用的 LP token 数量。
        allowance[owner][spender] = value;
        // 发出标准授权事件。
        emit Approval(owner, spender, value);
    }

    /// @notice 内部转移 LP token。
    /// @dev 只移动 LP token 余额，不会影响 Pair 储备；LP 赎回必须通过 Pair.burn。
    /// @param from 转出地址。
    /// @param to 接收地址。
    /// @param value 转移数量。
    function _transfer(address from, address to, uint value) private {
        // 扣除发送方余额；余额不足会由 SafeMath 回滚。
        balanceOf[from] = balanceOf[from].sub(value);
        // 增加接收方余额。
        balanceOf[to] = balanceOf[to].add(value);
        // 发出标准转账事件。
        emit Transfer(from, to, value);
    }

    /// @notice 授权 spender 花费调用者的 LP token。
    /// @dev 标准 ERC20 approve；会覆盖旧 allowance，而不是增量增加。
    /// @param spender 被授权地址。
    /// @param value 授权额度。
    /// @return 是否成功，成功时恒为 true。
    function approve(address spender, uint value) external returns (bool) {
        // msg.sender 主动授权 spender。
        _approve(msg.sender, spender, value);
        return true;
    }

    /// @notice 转移调用者自己的 LP token。
    /// @dev 仅转移 LP token 所有权，不会自动添加或移除底层流动性。
    /// @param to 接收地址。
    /// @param value 转移数量。
    /// @return 是否成功，成功时恒为 true。
    function transfer(address to, uint value) external returns (bool) {
        // msg.sender 转出自己的 LP token。
        _transfer(msg.sender, to, value);
        return true;
    }

    /// @notice 使用 allowance 从 from 转移 LP token 到 to。
    /// @dev 如果 allowance 为 uint(-1)，表示无限授权，不会递减；否则每次转账都会扣减额度。
    /// @param from LP token 转出地址。
    /// @param to LP token 接收地址。
    /// @param value 转移数量。
    /// @return 是否成功，成功时恒为 true。
    function transferFrom(address from, address to, uint value) external returns (bool) {
        // allowance 为 uint(-1) 时视为无限授权，不递减以节省 gas。
        if (allowance[from][msg.sender] != uint(-1)) {
            // 普通授权需要扣减本次花费额度。
            allowance[from][msg.sender] = allowance[from][msg.sender].sub(value);
        }
        // 按授权从 from 转给 to。
        _transfer(from, to, value);
        return true;
    }

    /// @notice 通过离线签名授权 spender 花费 owner 的 LP token。
    /// @dev 实现 EIP-2612 风格的 permit：owner 不需要发送 approve 交易，只需签名；
    ///      spender 或任意第三方提交签名后，合约用 EIP-712 摘要恢复签名者并写入 allowance。
    /// @param owner LP token 所有者，必须是签名者。
    /// @param spender 被授权花费 LP token 的地址。
    /// @param value 授权额度。
    /// @param deadline 签名过期时间戳。
    /// @param v ECDSA 签名参数 v。
    /// @param r ECDSA 签名参数 r。
    /// @param s ECDSA 签名参数 s。
    function permit(address owner, address spender, uint value, uint deadline, uint8 v, bytes32 r, bytes32 s) external {
        // 签名必须在截止时间前使用。
        require(deadline >= block.timestamp, 'UniswapV2: EXPIRED');
        // 按 EIP-712 规则生成待验签摘要，nonces[owner]++ 同时消耗当前 nonce。
        bytes32 digest = keccak256(
            abi.encodePacked(
                '\x19\x01',
                DOMAIN_SEPARATOR,
                keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, nonces[owner]++, deadline))
            )
        );
        // 从签名中恢复签名者地址。
        address recoveredAddress = ecrecover(digest, v, r, s);
        // 签名者必须是 owner，且不能恢复为 0 地址。
        require(recoveredAddress != address(0) && recoveredAddress == owner, 'UniswapV2: INVALID_SIGNATURE');
        // 验签通过后完成授权，用户无需单独发 approve 交易。
        _approve(owner, spender, value);
    }
}
