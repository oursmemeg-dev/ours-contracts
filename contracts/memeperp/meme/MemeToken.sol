// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {ITokenObserver, ITokenObserverFactory} from "../interfaces/ITokenObserver.sol";
import {IMemeReferralVault, IReferralVaultSource} from "../interfaces/IMemeReferralVault.sol";

/// @notice Fixed creation code so the vanity address depends only on the CREATE2 salt.
/// Metadata, supply and tax rates are initialized once by the launch deployer.
contract MemeToken is ERC20Burnable {
    enum Phase {
        Uninitialized,
        Curve,
        Migrated
    }

    error ZeroAddress();
    error UnauthorizedInitializer();
    error AlreadyInitialized();
    error InvalidObserver();
    error ObserverReentry();
    error TransferRestricted();
    error InvalidTax();
    error NotMigrated();
    error PermitExpired();
    error InvalidSignature();
    error NotTokenDeployer();

    bytes32 public constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    bytes32 public constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    address private immutable _initializer;
    bool public initialized;
    string private _tokenName;
    string private _tokenSymbol;

    address public deployer;
    address public launchFactory;
    address public curve;
    address public pair;
    address public migrator;
    address public taxProcessor;
    address public officialRouter;
    // meme the pair has sent the official router in the current transaction (see _transfer)
    uint256 private transient _routerInbound;

    Phase public phase;
    /// @notice ERC-1046-style token metadata URI (usually ipfs://...), may stay empty while metadata is served centrally
    string public tokenURI;

    uint16 public buyTaxBps;
    uint16 public sellTaxBps;
    uint16 public transferTaxBps;

    mapping(address => bool) public protocol;
    /// @notice Perpetual exchange core contracts of the token's coin-margined market: tax-exempt for ordinary transfers only, never on a
    /// leg with the official pair (otherwise buying straight into an exchange core vault, or withdrawing to the pair, would skip
    /// the buy / sell tax).
    mapping(address => bool) public coinAccount;
    bool public observersConfigured;
    bool private notifying;
    address[] private observers;

    bytes32 private _cachedDomainSeparator;
    uint256 private _cachedChainId;
    mapping(address => uint256) public nonces;

    event ObserverBound(address indexed factory, address indexed observer);
    event TaxCollected(address indexed from, address indexed to, uint256 amount);
    event Unlocked(address indexed pair, uint256 timestamp);

    constructor() ERC20("", "") {
        _initializer = msg.sender;
    }

    /// @notice Lets the project's deployer attach or rotate an off-chain metadata URI (IPFS or HTTP).
    function setTokenURI(string calldata uri) external {
        if (msg.sender != deployer) revert NotTokenDeployer();
        tokenURI = uri;
    }

    function initialize(
        string memory name_,
        string memory symbol_,
        string memory tokenURI_,
        address deployer_,
        address curve_,
        address launchFactory_,
        uint256 supply_,
        uint16 buyTax_,
        uint16 sellTax_,
        uint16 transferTax_
    ) external {
        if (msg.sender != _initializer) revert UnauthorizedInitializer();
        if (initialized) revert AlreadyInitialized();
        if (deployer_ == address(0) || curve_ == address(0) || launchFactory_ == address(0)) revert ZeroAddress();
        if (buyTax_ > 500 || sellTax_ > 500 || transferTax_ > 500) revert InvalidTax();

        initialized = true;
        _tokenName = name_;
        _tokenSymbol = symbol_;
        deployer = deployer_;
        launchFactory = launchFactory_;
        curve = curve_;
        tokenURI = tokenURI_;
        buyTaxBps = buyTax_;
        sellTaxBps = sellTax_;
        transferTaxBps = transferTax_;
        phase = Phase.Curve;

        _cachedChainId = block.chainid;
        _cachedDomainSeparator = _computeDomainSeparator(name_);
        _mint(curve_, supply_);
    }

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return block.chainid == _cachedChainId ? _cachedDomainSeparator : _computeDomainSeparator(_tokenName);
    }

    function _computeDomainSeparator(string memory name_) private view returns (bytes32) {
        return keccak256(
            abi.encode(
                DOMAIN_TYPEHASH, keccak256(bytes(name_)), keccak256(bytes("1")), block.chainid, address(this)
            )
        );
    }

    function configureObservers(address[] calldata factories, address[] calldata system) external {
        if (msg.sender != launchFactory || observersConfigured) revert UnauthorizedInitializer();
        if (!initialized || balanceOf(curve) != totalSupply() || factories.length > 8) revert InvalidObserver();
        observersConfigured = true;
        notifying = true;
        for (uint256 i; i < factories.length; ++i) {
            address observer = ITokenObserverFactory(factories[i]).createTokenObserver(system);
            if (observer.code.length == 0 || ITokenObserver(observer).token() != address(this)) revert InvalidObserver();
            for (uint256 j; j < observers.length; ++j) {
                if (observers[j] == observer) revert InvalidObserver();
            }
            observers.push(observer);
            emit ObserverBound(factories[i], observer);
        }
        notifying = false;
    }

    function bindPair(address pair_) external {
        if (msg.sender != launchFactory || pair != address(0) || pair_ == address(0) || pair_.code.length == 0) {
            revert UnauthorizedInitializer();
        }
        pair = pair_;
    }

    function bindMigrator(address migrator_) external {
        if (msg.sender != launchFactory || migrator != address(0) || migrator_ == address(0)) {
            revert UnauthorizedInitializer();
        }
        migrator = migrator_;
        protocol[migrator_] = true;
    }

    function bindRouter(address router_) external {
        if (msg.sender != launchFactory || officialRouter != address(0) || router_ == address(0)) {
            revert UnauthorizedInitializer();
        }
        officialRouter = router_;
    }

    function bindTaxProcessor(address processor) external {
        if (msg.sender != launchFactory || taxProcessor != address(0) || processor == address(0)) {
            revert UnauthorizedInitializer();
        }
        taxProcessor = processor;
        protocol[processor] = true;
    }

    /// @notice Trusted protocol destinations are tax-exempt and may receive during the curve phase.
    function setProtocol(address account, bool enabled) external {
        if (msg.sender != launchFactory) revert UnauthorizedInitializer();
        protocol[account] = enabled;
    }

    function setCoinAccount(address account, bool enabled) external {
        if (msg.sender != launchFactory) revert UnauthorizedInitializer();
        coinAccount[account] = enabled;
    }

    /// @notice Called by the migrator only after the official pair holds the seed and LP is locked.
    function unlock() external {
        if (msg.sender != migrator || phase != Phase.Curve || pair == address(0) || taxProcessor == address(0)) {
            revert UnauthorizedInitializer();
        }
        phase = Phase.Migrated;
        emit Unlocked(pair, block.timestamp);
    }

    function tokenObservers() external view returns (address[] memory) {
        return observers;
    }

    function name() public view override returns (string memory) {
        return _tokenName;
    }

    function symbol() public view override returns (string memory) {
        return _tokenSymbol;
    }

    function permit(
        address owner,
        address spender,
        uint256 value,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        if (block.timestamp > deadline) revert PermitExpired();
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, nonces[owner]++, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), structHash));
        // secp256k1n / 2: reject the malleated high-s twin without pulling in the full ECDSA library (size budget).
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) revert InvalidSignature();
        if (v != 27 && v != 28) revert InvalidSignature();
        address recovered = ecrecover(digest, v, r, s);
        if (recovered == address(0) || recovered != owner) revert InvalidSignature();
        _approve(owner, spender, value);
    }

    function burn(uint256 amount) public override {
        if (phase != Phase.Migrated) revert NotMigrated();
        _burn(msg.sender, amount);
    }

    function burnFrom(address account, uint256 amount) public override {
        if (phase != Phase.Migrated) revert NotMigrated();
        super.burnFrom(account, amount);
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        if (amount == 0) {
            super._transfer(from, to, 0);
            return;
        }
        if (phase == Phase.Curve) {
            _authorizeCurveTransfer(from, to);
            super._transfer(from, to, amount);
            return;
        }
        if (phase != Phase.Migrated) revert TransferRestricted();
        if (from == to) {
            super._transfer(from, to, amount);
            return;
        }

        // The router's exemption covers only what the pair sent it in this transaction (e.g. the meme
        // leg of removeLiquidityETH); anything else the router moves (a sweep or multicall on a future router) is taxed.
        bool pairToRouter = from == pair && to == officialRouter;
        bool routerForward = !pairToRouter && from == officialRouter && amount <= _routerInbound;
        if (routerForward) _routerInbound -= amount;
        uint256 tax = routerForward ? 0 : _taxFor(from, to, amount);
        if (tax == 0) {
            if (pairToRouter) _routerInbound += amount;
            super._transfer(from, to, amount);
            return;
        }
        uint256 net = amount - tax;
        if (pairToRouter) _routerInbound += net;
        super._transfer(from, to, net);
        // the inviter's share goes to the referral vault; TaxCollected still reports the whole tax charged
        super._transfer(from, taxProcessor, tax - _taxRebate(from, to, tax));
        emit TaxCollected(from, to, tax);
    }

    /// @dev Moves the inviter's share of `tax` (fixed 20% meme referral rebate) to the launch factory's
    /// MemeReferralVault and credits it there. The trader is the buyer on a leg out of the pair (or out of the
    /// router), otherwise the sender. Any failing read skips the rebate; it never blocks the transfer.
    function _taxRebate(address from, address to, uint256 tax) private returns (uint256 rebate) {
        address vault;
        try IReferralVaultSource(launchFactory).referralVault{gas: 30_000}() returns (address v) {
            vault = v;
        } catch {
            return 0;
        }
        if (vault == address(0) || from == vault || to == vault) return 0;
        address trader = from == pair || from == officialRouter ? to : from;
        address referrer;
        try IMemeReferralVault(vault).rebateOf{gas: 100_000}(trader, tax) returns (address r, uint256 a) {
            (referrer, rebate) = (r, a);
        } catch {
            return 0;
        }
        if (referrer == address(0) || rebate == 0 || rebate > tax) return 0;
        super._transfer(from, vault, rebate);
        IMemeReferralVault(vault).credit(referrer, trader, address(this), tax, rebate);
    }

    function _authorizeCurveTransfer(address from, address to) private view {
        if (from == address(0) || to == address(0)) return;
        if (from == curve && (protocol[to] || !_isContract(to))) return;
        if (to == curve) return;
        // only the migrator seeds the official pair: a protocol address (the launcher's miningReserve is one) sending
        // the meme there before graduation could leave reserves or LP behind and make the migration revert forever
        if (protocol[from] && (protocol[to] || (to == pair && from == migrator))) return;
        if (protocol[from] && !_isContract(to)) return;
        if (!_isContract(from) && (protocol[to] || !_isContract(to))) return;
        revert TransferRestricted();
    }

    function _taxFor(address from, address to, uint256 amount) private view returns (uint256) {
        if (from == address(0) || to == address(0)) return 0;
        bool exempt;
        if (from == officialRouter) {
            // a router transfer that is not forwarding the pair's payout is taxed like any transfer
            exempt = protocol[to] || to == taxProcessor;
        } else {
            exempt = protocol[from] || protocol[to] || from == taxProcessor || to == taxProcessor
                || (from != pair && to != pair && (coinAccount[from] || coinAccount[to]));
        }
        if (exempt) return 0;
        uint256 bps = from == pair ? buyTaxBps : to == pair ? sellTaxBps : transferTaxBps;
        return (amount * bps) / 10_000;
    }

    function _afterTokenTransfer(address from, address to, uint256 amount) internal override {
        if (notifying || observers.length == 0 || from == to || amount == 0) return;
        notifying = true;
        for (uint256 i; i < observers.length; ++i) {
            if (
                ITokenObserver(observers[i]).onBalanceChange(from, to, amount)
                    != ITokenObserver.onBalanceChange.selector
            ) revert InvalidObserver();
        }
        notifying = false;
    }

    function _isContract(address account) private view returns (bool) {
        uint256 size;
        assembly {
            size := extcodesize(account)
        }
        if (size == 0) return false;
        // EIP-7702 delegated EOAs carry a 23-byte designator (0xef0100 ++ address). Treat them as wallets.
        if (size == 23) {
            uint256 word;
            assembly {
                extcodecopy(account, 0, 0, 23)
                word := mload(0)
            }
            if (word >> 232 == 0xef0100) return false;
        }
        return true;
    }
}
