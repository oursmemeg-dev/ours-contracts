// SPDX-License-Identifier: GPL-2.0-or-later

pragma solidity ^0.8.0;

import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

import "../../role/RoleModule.sol";

// One-click trading sessions for the sequenced market order path.
//
// A user signs one TradingSession message with the wallet. It authorizes a session key (a key the web app generates
// and keeps in the browser) to sign sequenced market orders for the account until `expiresAt`, at most 30 days
// ahead. The platform relays the authorization (`authorizeBySig`), so it costs the user no gas; the user may also
// send it directly (`authorize`).
//
// What a session key may do is deliberately narrow (`allows`, checked by SequencedSettlementRouter for every order a
// session key signed):
//   - only sequenced market orders (the router accepts nothing else): open and close positions;
//   - the order's receiver and cancellationReceiver must be the account itself and there is no UI fee receiver, so
//     a close always pays the account, never someone else;
//   - the order's service fee is capped (`maxServiceFee`), so a leaked key cannot drain the vault through fees;
//   - the order carries no referral code: the perpetual exchange core binds the account to the order's code, so a leaked key could otherwise
//     point the account at its own code and collect rebates on every trade. Binding a code takes a wallet-signed order.
// It cannot withdraw from SequencerVault (withdrawals are signed by the wallet), move tokens, approve anything or
// change the session itself. A session key only signs; it never holds funds or sends transactions.
//
// Revoking sets the expiry to now and burns the account's authorization nonce (pending signed renewals die with it):
// orders in batches cut off before that still settle, later ones fail as their own (the router never reverts a batch
// over a session), so revoking cannot be used to block other users' orders. A session is judged by the continuous
// authorization interval that covers the batch cutoff, so renewing after an expiry cannot revive an order whose batch
// was cut off while the session was dead.
//
// revokeAll: kills every session key the account authorized so far, on every device, at once:
// keys authorized in another browser are not known to the current one, so `revoke(session)` alone could not reach
// them. It works like `revoke` for each of them: batches cut off before it still settle, later orders fail; a key
// authorized again afterwards starts a new interval (no earlier than the second after the revocation).
// Configurable service fee ceiling: `maxServiceFee` can be adjusted by CONFIG_KEEPER via `setMaxServiceFee`, bounded
// by the immutable deployment ceiling `maxServiceFeeCap`, so even if CONFIG_KEEPER is compromised, a leaked session key
// can never pay more than `maxServiceFeeCap` per order. If the cap is lowered, already-accepted but unsettled session
// orders exceeding the new cap fail individually with SeqSessionNotAllowed (no service fee charged, batch not reverted).
contract TradingSessionRegistry is RoleModule {
    uint256 public constant MAX_DURATION = 30 days;

    bytes32 public constant TRADING_SESSION_TYPEHASH =
        keccak256("TradingSession(address account,address session,uint64 expiresAt,uint256 nonce,uint256 deadline)");
    bytes32 public constant REVOKE_ALL_TYPEHASH =
        keccak256("RevokeAllSessions(address account,uint256 nonce,uint256 deadline)");
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("MemePerpTradingSession");
    bytes32 private constant VERSION_HASH = keccak256("1");

    // most service fee a session-signed order may carry (raw units of the router's service fee token);
    // CONFIG_KEEPER may change it within maxServiceFeeCap
    uint256 public maxServiceFee;
    // hard ceiling for maxServiceFee, fixed at deployment
    uint256 public immutable maxServiceFeeCap;

    // account => session key => expiry (unix seconds). Never reset to 0 once set: 0 means "never a session key",
    // which the router treats as an ordinary (invalid) signature
    mapping(address => mapping(address => uint64)) public sessionExpiry;
    // start (unix seconds) of the session's current continuous authorization: a renewal while the session is still
    // alive keeps it, one after expiry or revocation starts a new interval. An order whose batch was cut off before
    // it cannot become valid through a later renewal (no free option on a known batch price)
    mapping(address => mapping(address => uint64)) public sessionValidFrom;
    mapping(address => uint256) public nonces;
    // revokeAll: unix seconds of the account's last revokeAll (0 = never), plus a monotonic generation counter so a
    // second revokeAll can never overwrite an earlier generation's cutoff and revive an already-revoked session
    struct SessionInterval {
        uint64 start;
        uint64 end;
    }

    mapping(address => uint64) public revokedAllAt;
    mapping(address => uint64) public revokeGeneration;
    mapping(address => mapping(uint64 => uint64)) public generationRevokedAt;
    mapping(address => mapping(address => uint64)) public sessionGeneration;
    mapping(address => mapping(address => SessionInterval[])) private _closedIntervals;

    event SessionAuthorized(address indexed account, address indexed session, uint64 expiresAt);
    event SessionRevoked(address indexed account, address indexed session);
    event AllSessionsRevoked(address indexed account, uint64 at);
    event MaxServiceFeeUpdated(uint256 previous, uint256 current);

    error SessionInvalidKey();
    error SessionInvalidExpiry(uint64 expiresAt, uint256 max);
    error SessionSignatureExpired(uint256 deadline);
    error SessionBadNonce(uint256 nonce, uint256 expected);
    error SessionBadSignature(address signer, address account);
    error SessionServiceFeeAboveCap(uint256 fee, uint256 cap);

    constructor(RoleStore _roleStore, uint256 _maxServiceFee, uint256 _maxServiceFeeCap) RoleModule(_roleStore) {
        if (_maxServiceFee > _maxServiceFeeCap) revert SessionServiceFeeAboveCap(_maxServiceFee, _maxServiceFeeCap);
        maxServiceFeeCap = _maxServiceFeeCap;
        maxServiceFee = _maxServiceFee;
        emit MaxServiceFeeUpdated(0, _maxServiceFee);
    }

    // Updates the per-order service fee cap for session-signed orders, bounded by the immutable ceiling.
    function setMaxServiceFee(uint256 _maxServiceFee) external onlyConfigKeeper {
        if (_maxServiceFee > maxServiceFeeCap) revert SessionServiceFeeAboveCap(_maxServiceFee, maxServiceFeeCap);
        emit MaxServiceFeeUpdated(maxServiceFee, _maxServiceFee);
        maxServiceFee = _maxServiceFee;
    }

    function domainSeparator() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    function getSessionDigest(
        address account,
        address session,
        uint64 expiresAt,
        uint256 nonce,
        uint256 deadline
    ) public view returns (bytes32) {
        return
            ECDSA.toTypedDataHash(
                domainSeparator(),
                keccak256(abi.encode(TRADING_SESSION_TYPEHASH, account, session, expiresAt, nonce, deadline))
            );
    }

    // the account sends the authorization itself
    function authorize(address session, uint64 expiresAt) external {
        _authorize(msg.sender, session, expiresAt);
    }

    // anyone (the platform's relayer) submits the account's signed authorization
    function authorizeBySig(
        address account,
        address session,
        uint64 expiresAt,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) external {
        if (block.timestamp > deadline) revert SessionSignatureExpired(deadline);
        if (nonce != nonces[account]) revert SessionBadNonce(nonce, nonces[account]);
        address signer = ECDSA.recover(getSessionDigest(account, session, expiresAt, nonce, deadline), signature);
        if (signer != account) revert SessionBadSignature(signer, account);
        nonces[account] = nonce + 1;
        _authorize(account, session, expiresAt);
    }

    // also burns the account's authorization nonce, so a signed renewal not yet submitted cannot bring the key back
    function revoke(address session) external {
        if (sessionExpiry[msg.sender][session] > block.timestamp) sessionExpiry[msg.sender][session] = uint64(block.timestamp);
        nonces[msg.sender] += 1;
        emit SessionRevoked(msg.sender, session);
    }

    // ends every session key of the caller (all devices) and burns the authorization nonce
    function revokeAll() external {
        _revokeAll(msg.sender);
    }

    // EIP-712 digest for gasless revocation of all session keys across every device (allows 0-BNB users to disable one-click trading immediately).
    function getRevokeAllDigest(address account, uint256 nonce, uint256 deadline) public view returns (bytes32) {
        return ECDSA.toTypedDataHash(domainSeparator(), keccak256(abi.encode(REVOKE_ALL_TYPEHASH, account, nonce, deadline)));
    }

    function revokeAllBySig(
        address account,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) external {
        if (block.timestamp > deadline) revert SessionSignatureExpired(deadline);
        if (nonce != nonces[account]) revert SessionBadNonce(nonce, nonces[account]);
        address signer = ECDSA.recover(getRevokeAllDigest(account, nonce, deadline), signature);
        if (signer != account) revert SessionBadSignature(signer, account);
        _revokeAll(account);
    }

    function _revokeAll(address account) internal {
        uint64 now64 = uint64(block.timestamp);
        uint64 gen = revokeGeneration[account];
        generationRevokedAt[account][gen] = now64;
        revokeGeneration[account] = gen + 1;
        revokedAllAt[account] = now64;
        nonces[account] += 1;
        emit AllSessionsRevoked(account, now64);
    }

    // when the session's current authorization ends (unix seconds): its expiry, or the revokeAll timestamp of the
    // generation in which this session was authorized if that came first. 0 = never authorized
    function sessionEnd(address account, address session) public view returns (uint64 end) {
        end = sessionExpiry[account][session];
        uint64 genRevoked = generationRevokedAt[account][sessionGeneration[account][session]];
        if (genRevoked != 0 && genRevoked < end) end = genRevoked;
    }

    // the key signed for the account at some point (expired or revoked included): the router then judges the order
    // by `allows` instead of rejecting the signature
    function isSessionKey(address account, address session) external view returns (bool) {
        return sessionExpiry[account][session] != 0;
    }

    function _wasAliveAt(address account, address session, uint256 cutoffMs) private view returns (bool) {
        if (
            uint256(sessionValidFrom[account][session]) * 1000 <= cutoffMs
                && uint256(sessionEnd(account, session)) * 1000 > cutoffMs
        ) {
            return true;
        }
        SessionInterval[] storage hist = _closedIntervals[account][session];
        for (uint256 i = hist.length; i > 0;) {
            unchecked {
                --i;
            }
            SessionInterval memory iv = hist[i];
            if (uint256(iv.end) * 1000 <= cutoffMs) break;
            if (uint256(iv.start) * 1000 <= cutoffMs) return true;
        }
        return false;
    }

    // whether an order the session key signed may execute for the account in a batch cut off at `cutoffMs`
    function allows(
        address account,
        address session,
        uint256 cutoffMs,
        address receiver,
        address cancellationReceiver,
        address uiFeeReceiver,
        uint256 serviceFee,
        bytes32 referralCode
    ) external view returns (bool) {
        // alive at the cutoff, within the continuous authorization that covers it
        return
            _wasAliveAt(account, session, cutoffMs) &&
            receiver == account &&
            cancellationReceiver == account &&
            uiFeeReceiver == address(0) &&
            referralCode == bytes32(0) &&
            serviceFee <= maxServiceFee;
    }

    function _authorize(address account, address session, uint64 expiresAt) internal {
        if (session == address(0) || session == account) revert SessionInvalidKey();
        if (expiresAt <= block.timestamp || expiresAt > block.timestamp + MAX_DURATION)
            revert SessionInvalidExpiry(expiresAt, block.timestamp + MAX_DURATION);
        // a new interval after an expiry, a revoke or a revokeAll; never in the same second as the revokeAll, so the
        // revocation cannot be read as covering the new authorization. Preserve any non-empty closed interval so
        // revoke + re-authorize cannot retroactively void orders in an already-cut-off batch.
        uint64 prevEnd = sessionEnd(account, session);
        if (prevEnd <= block.timestamp) {
            uint64 prevStart = sessionValidFrom[account][session];
            if (prevEnd > prevStart) {
                _closedIntervals[account][session].push(SessionInterval({start: prevStart, end: prevEnd}));
            }
            uint64 revokedAt = revokedAllAt[account];
            sessionValidFrom[account][session] = revokedAt >= block.timestamp ? revokedAt + 1 : uint64(block.timestamp);
            sessionGeneration[account][session] = revokeGeneration[account];
        }
        sessionExpiry[account][session] = expiresAt;
        emit SessionAuthorized(account, session, expiresAt);
    }
}
