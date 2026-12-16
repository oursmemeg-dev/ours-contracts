// SPDX-License-Identifier: GPL-2.0-or-later

pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

import "../../role/RoleModule.sol";
import "./SequencerRoles.sol";

// Margin account of the sequenced market order path.
//
// Users deposit collateral here before signing orders. The sequencer only accepts an order whose collateral is
// covered by the user's balance, and the settlement router (a CONTROLLER) moves that collateral into the OrderVault
// when the batch settles. Funds must not leave between the fill (off-chain, at the batch price) and the settlement,
// otherwise a user could see the batch price and pull the collateral to dodge an unfavourable fill. So a withdrawal
// is either
//   - instant, co-signed by the sequencer's WITHDRAW_SIGNER key (it releases only balance not reserved by unsettled
//     orders; a key of its own, not the batch signer), or
//   - requested on-chain and executable after `withdrawalDelay`; the sequencer stops accepting orders against a
//     requested amount as soon as it sees the request.
// On top of that, the router freezes an account while a batch that fills an increase order of it is unsettled:
// the sequencer reserves the collateral on chain at commit, not only in its own bookkeeping. The freeze
// expires with the batch's settlement window, so the funds cannot be locked by a batch that never settles.
contract SequencerVault is ReentrancyGuard, RoleModule {
    using SafeERC20 for IERC20;

    bytes32 public constant WITHDRAW_TYPEHASH =
        keccak256("Withdraw(address account,address token,uint256 amount,address receiver,uint256 nonce,uint256 deadline)");
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    uint256 public constant MAX_WITHDRAWAL_DELAY = 1 days;
    // A freeze only covers a batch that is still settling; a request this far past ready is paid out
    // even while frozen, so a captured sequencer cannot keep renewing freezes to lock margin forever
    uint256 public constant FREEZE_ESCAPE_AFTER = 6 hours;

    struct WithdrawalRequest {
        uint256 amount;
        uint256 readyAt;
    }

    // unsettled batches that freeze the account, and the latest expiry among them
    struct Freeze {
        uint32 count;
        uint64 until;
    }

    // account => token => balance
    mapping(address => mapping(address => uint256)) public balanceOf;
    // token => sum of balances, so tokens sent here by mistake are not counted
    mapping(address => uint256) public totalBalance;
    mapping(address => mapping(address => WithdrawalRequest)) public withdrawalRequests;
    mapping(address => mapping(uint256 => bool)) public usedWithdrawNonces;
    mapping(address => Freeze) public freezes;
    // active freeze counts keyed by each batch's exact expiry timestamp so one batch's release cannot steal another's
    mapping(address => mapping(uint64 => uint32)) private _freezeCountsAtUntil;
    mapping(address => uint64[]) private _freezeUntils;
    // User preference: EOAs and EIP-7702 delegated wallets default to auto-deposit enabled (can disable via setAutoDeposit(false));
    // regular smart contracts (e.g. PaymentSplitter, locked treasuries) default to disabled to prevent locked funds and must opt in via setAutoDeposit(true).
    mapping(address => bool) private _autoDepositDisabled;
    mapping(address => bool) public autoDepositOptIn;

    uint256 public withdrawalDelay;
    // the settlement router, the only address that can move balances out for orders (set once): the perpetual exchange core hands
    // CONTROLLER to many contracts, none of which should be able to touch margin held here
    address public router;

    event Deposited(address indexed account, address indexed token, uint256 amount);
    event TransferredOut(address indexed account, address indexed token, uint256 amount, address receiver);
    event WithdrawalRequested(address indexed account, address indexed token, uint256 amount, uint256 readyAt);
    event Withdrawn(address indexed account, address indexed token, uint256 amount, address receiver, bool instant);
    event WithdrawalDelaySet(uint256 delay);
    event RouterSet(address router);
    event AccountsFrozen(address[] accounts, uint64 until);
    event AccountsReleased(address[] accounts, uint64 until);
    event AutoDepositSet(address indexed account, bool enabled);

    error SequencerVaultInsufficientBalance(address account, address token, uint256 balance, uint256 amount);
    error SequencerVaultZeroAmount();
    error SequencerVaultInvalidReceiver();
    error SequencerVaultWithdrawalNotReady(uint256 readyAt);
    error SequencerVaultNoWithdrawalRequest();
    error SequencerVaultDeadlinePassed(uint256 deadline);
    error SequencerVaultNonceUsed(uint256 nonce);
    error SequencerVaultInvalidSigner(address signer);
    error SequencerVaultInvalidDelay(uint256 delay);
    error SequencerVaultUnauthorized(address account);
    error SequencerVaultRouterSet();
    error SequencerVaultFrozen(address account, uint64 until);
    error SequencerVaultInvalidFreeze(uint64 until);

    constructor(RoleStore _roleStore, uint256 _withdrawalDelay) RoleModule(_roleStore) {
        _setWithdrawalDelay(_withdrawalDelay);
    }

    function setWithdrawalDelay(uint256 delay) external onlyConfigKeeper {
        _setWithdrawalDelay(delay);
    }

    function setRouter(address _router) external onlyConfigKeeper {
        if (router != address(0) || _router == address(0)) revert SequencerVaultRouterSet();
        router = _router;
        emit RouterSet(_router);
    }

    function deposit(address token, uint256 amount) external nonReentrant {
        _deposit(token, amount, msg.sender, msg.sender);
    }

    // deposit for another account, e.g. a frontend helper that bundles approve + deposit
    function depositFor(address token, uint256 amount, address account) external nonReentrant {
        _deposit(token, amount, account, msg.sender);
    }

    /// @notice Controls whether protocol revenue and rebate contracts may automatically deposit USDC into the caller's SequencerVault on settlement (default enabled for EOAs/EIP-7702; regular contracts must opt in).
    function setAutoDeposit(bool enabled) external {
        _autoDepositDisabled[msg.sender] = !enabled;
        autoDepositOptIn[msg.sender] = enabled;
        emit AutoDepositSet(msg.sender, enabled);
    }

    /// @notice Returns whether permissionless auto-deposit is disabled for `account`: false by default for EOAs and EIP-7702 wallets, true by default for regular contracts unless opted in.
    function autoDepositDisabled(address account) public view returns (bool) {
        if (_autoDepositDisabled[account]) return true;
        if (_isEoaOrEip7702(account)) return false;
        return !autoDepositOptIn[account];
    }

    function _isEoaOrEip7702(address account) private view returns (bool) {
        uint256 size = account.code.length;
        if (size == 0) return true;
        if (size != 23) return false;
        uint256 word;
        assembly ("memory-safe") {
            extcodecopy(account, 0, 0, 23)
            word := mload(0)
        }
        return word >> 232 == 0xef0100;
    }

    // Deposits collateral into `account`'s vault balance using the account's EIP-2612 permit signature (single-tx approve + deposit, or gasless relay for 0-BNB users).
    function depositWithPermit(
        address token,
        uint256 amount,
        address account,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external nonReentrant {
        if (amount == 0) revert SequencerVaultZeroAmount();
        if (account == address(0)) revert SequencerVaultInvalidReceiver();
        if (block.timestamp > deadline) revert SequencerVaultDeadlinePassed(deadline);
        // Only the account itself or a trusted SETTLEMENT_KEEPER may tolerate a front-run permit failure;
        // any untrusted third party must execute a genuine permit to prevent forged empty signatures from draining an existing allowance.
        if (msg.sender == account || roleStore.hasRole(msg.sender, SequencerRoles.SETTLEMENT_KEEPER)) {
            try IERC20Permit(token).permit(account, address(this), amount, deadline, v, r, s) {} catch {}
        } else {
            uint256 nonceBefore = IERC20Permit(token).nonces(account);
            IERC20Permit(token).permit(account, address(this), amount, deadline, v, r, s);
            if (IERC20Permit(token).nonces(account) != nonceBefore + 1) revert SequencerVaultUnauthorized(msg.sender);
        }
        _deposit(token, amount, account, account);
    }

    // the settlement router moves collateral of a settled order into the OrderVault
    function transferOut(address account, address token, uint256 amount, address receiver) external nonReentrant {
        if (msg.sender != router) revert SequencerVaultUnauthorized(msg.sender);
        _debit(account, token, amount);
        IERC20(token).safeTransfer(receiver, amount);
        emit TransferredOut(account, token, amount, receiver);
    }

    // the router reserves the accounts of a committed batch: no withdrawal of theirs until it is settled or expires
    function freeze(address[] calldata accounts, uint64 until) external {
        if (msg.sender != router) revert SequencerVaultUnauthorized(msg.sender);
        if (until <= block.timestamp) revert SequencerVaultInvalidFreeze(until);
        for (uint256 i; i < accounts.length; i++) {
            address account = accounts[i];
            _pruneAndSyncFreeze(account);
            uint32 prev = _freezeCountsAtUntil[account][until];
            if (prev == 0) _freezeUntils[account].push(until);
            _freezeCountsAtUntil[account][until] = prev + 1;
            Freeze storage f = freezes[account];
            f.count += 1;
            if (until > f.until) f.until = until;
        }
        emit AccountsFrozen(accounts, until);
    }

    // the router releases them once every intent of the batch was tried; an expired batch unblocks on its own.
    // `until` identifies this batch's freeze: only the matching active timestamp's count is decremented, and any
    // expired timestamps are pruned so late releases can never steal active counts from newer batches.
    function release(address[] calldata accounts, uint64 until) external {
        if (msg.sender != router) revert SequencerVaultUnauthorized(msg.sender);
        for (uint256 i; i < accounts.length; i++) {
            address account = accounts[i];
            if (until > block.timestamp) {
                uint32 c = _freezeCountsAtUntil[account][until];
                if (c != 0) _freezeCountsAtUntil[account][until] = c - 1;
            }
            _pruneAndSyncFreeze(account);
        }
        emit AccountsReleased(accounts, until);
    }

    function isFrozen(address account) external view returns (bool) {
        return freezes[account].until > block.timestamp;
    }

    // a new request replaces the previous one and restarts the delay
    function requestWithdrawal(address token, uint256 amount) external {
        if (amount == 0) revert SequencerVaultZeroAmount();
        uint256 readyAt = block.timestamp + withdrawalDelay;
        withdrawalRequests[msg.sender][token] = WithdrawalRequest(amount, readyAt);
        emit WithdrawalRequested(msg.sender, token, amount, readyAt);
    }

    function cancelWithdrawal(address token) external {
        delete withdrawalRequests[msg.sender][token];
        emit WithdrawalRequested(msg.sender, token, 0, 0);
    }

    // pays min(requested, balance): settlements after the request may have used part of the balance
    function executeWithdrawal(address token, address receiver) external nonReentrant returns (uint256 amount) {
        WithdrawalRequest memory request = withdrawalRequests[msg.sender][token];
        if (request.amount == 0) revert SequencerVaultNoWithdrawalRequest();
        if (block.timestamp < request.readyAt) revert SequencerVaultWithdrawalNotReady(request.readyAt);
        delete withdrawalRequests[msg.sender][token];
        uint256 balance = balanceOf[msg.sender][token];
        amount = request.amount < balance ? request.amount : balance;
        bool escape = block.timestamp >= request.readyAt + FREEZE_ESCAPE_AFTER;
        _withdraw(msg.sender, token, amount, receiver, false, escape);
    }

    function withdrawWithSignature(
        address token,
        uint256 amount,
        address receiver,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) external nonReentrant {
        if (block.timestamp > deadline) revert SequencerVaultDeadlinePassed(deadline);
        if (usedWithdrawNonces[msg.sender][nonce]) revert SequencerVaultNonceUsed(nonce);
        usedWithdrawNonces[msg.sender][nonce] = true;
        bytes32 structHash = keccak256(abi.encode(WITHDRAW_TYPEHASH, msg.sender, token, amount, receiver, nonce, deadline));
        address signer = ECDSA.recover(ECDSA.toTypedDataHash(domainSeparator(), structHash), signature);
        if (!roleStore.hasRole(signer, SequencerRoles.WITHDRAW_SIGNER)) revert SequencerVaultInvalidSigner(signer);
        _withdraw(msg.sender, token, amount, receiver, true, false);
    }

    function domainSeparator() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256("MemePerpSequencerVault"), keccak256("1"), block.chainid, address(this)));
    }

    function _deposit(address token, uint256 amount, address account, address payer) internal {
        if (amount == 0) revert SequencerVaultZeroAmount();
        if (account == address(0)) revert SequencerVaultInvalidReceiver();
        uint256 before = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(payer, address(this), amount);
        uint256 received = IERC20(token).balanceOf(address(this)) - before;
        balanceOf[account][token] += received;
        totalBalance[token] += received;
        emit Deposited(account, token, received);
    }

    function _withdraw(address account, address token, uint256 amount, address receiver, bool instant, bool ignoreFreeze)
        internal
    {
        if (amount == 0) revert SequencerVaultZeroAmount();
        if (receiver == address(0)) revert SequencerVaultInvalidReceiver();
        Freeze memory f = freezes[account];
        if (f.until > block.timestamp && !ignoreFreeze) revert SequencerVaultFrozen(account, f.until);
        if (f.until != 0 && f.until <= block.timestamp) _pruneAndSyncFreeze(account);
        _debit(account, token, amount);
        IERC20(token).safeTransfer(receiver, amount);
        emit Withdrawn(account, token, amount, receiver, instant);
    }

    function _pruneAndSyncFreeze(address account) private {
        uint64[] storage untils = _freezeUntils[account];
        mapping(uint64 => uint32) storage counts = _freezeCountsAtUntil[account];
        uint32 totalCount;
        uint64 maxUntil;
        uint256 i;
        while (i < untils.length) {
            uint64 u = untils[i];
            uint32 c = counts[u];
            if (u <= block.timestamp || c == 0) {
                if (c != 0) counts[u] = 0;
                untils[i] = untils[untils.length - 1];
                untils.pop();
            } else {
                totalCount += c;
                if (u > maxUntil) maxUntil = u;
                unchecked {
                    ++i;
                }
            }
        }
        freezes[account] = Freeze(totalCount, maxUntil);
    }

    function _debit(address account, address token, uint256 amount) internal {
        uint256 balance = balanceOf[account][token];
        if (balance < amount) revert SequencerVaultInsufficientBalance(account, token, balance, amount);
        balanceOf[account][token] = balance - amount;
        totalBalance[token] -= amount;
    }

    function _setWithdrawalDelay(uint256 delay) internal {
        if (delay == 0 || delay > MAX_WITHDRAWAL_DELAY) revert SequencerVaultInvalidDelay(delay);
        withdrawalDelay = delay;
        emit WithdrawalDelaySet(delay);
    }
}
