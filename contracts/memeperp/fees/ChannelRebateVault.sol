// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IMarketRegistry, MarketModules} from "../interfaces/IMarketRegistry.sol";
import {IChannelRebateVault} from "../interfaces/IChannelRebateVault.sol";
import {ProjectRegistry} from "../revenue/ProjectRegistry.sol";

/// @notice On-chain Partner Channel Attribution & Rebate Settlement Vault.
/// - Channel extra rebates are completely independent from the platform's 20% fee share.
/// - Perp distributors (`PerpFeeRouter`, `RevenueDistributor`) record per-trade channel rebates on-chain and
///   transfer + distribute them directly to each channel's `payout` address on every fee collection (`collect()`).
/// - Bonding curves (`CurvePool`) escrow per-trade channel rebates here and flush them directly to each channel's
///   `payout` address on every revenue sweep (`sweepRevenue()`).
/// - Supports both EIP-712 wallet-signed channel bindings (`bindChannelBySig`) and per-order signed `dataList[0]`
///   tags (`bytes4("OURS") | bytes14(trafficKey) | bytes14(walletKey)`), eliminating off-chain attribution hijacking.
contract ChannelRebateVault is Ownable2Step, ReentrancyGuard, IChannelRebateVault {
    error Invalid();
    error Unauthorized();
    error ChannelLimitReached();
    error SignatureExpired(uint256 deadline);
    error BadNonce(uint256 expected, uint256 actual);
    error BadSignature();
    error NothingToClaim();
    error TransferFailed();

    uint16 public constant BPS = 10_000;
    uint16 public constant MAX_SINGLE_CHANNEL_BPS = 2_000; // 20% max per single channel
    uint16 public constant HARD_MAX_COMBINED_BPS = 3_000; // 30% hard ceiling across traffic + wallet
    uint256 public constant MAX_CHANNELS = 128;
    bytes4 public constant CHANNEL_TAG_MAGIC = 0x4f555253; // "OURS"

    uint8 public constant KIND_WALLET = 1;
    uint8 public constant KIND_TRAFFIC = 2;
    uint8 public constant KIND_HYBRID = 3;

    uint8 public constant ROLE_TRAFFIC = 1;
    uint8 public constant ROLE_WALLET = 2;

    uint256 private constant ERC20_PUSH_GAS = 90_000;
    uint256 private constant NATIVE_PUSH_GAS = 50_000;

    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("OursChannelRebateVault");
    bytes32 private constant VERSION_HASH = keccak256("1");
    bytes32 public constant BIND_CHANNEL_TYPEHASH =
        keccak256("BindChannel(address account,bytes14 trafficKey,bytes14 walletKey,uint256 nonce,uint256 deadline)");

    struct Channel {
        address payout;
        uint16 perpBps;
        uint16 memeBps;
        uint8 kind;
        bool enabled;
        bool exists;
        uint32 windowSeconds;
    }

    struct ChannelInput {
        string slug;
        address payout;
        uint16 perpBps;
        uint16 memeBps;
        uint8 kind;
        uint32 windowSeconds;
        bool enabled;
    }

    struct AccountBinding {
        bytes14 trafficKey;
        uint64 trafficBoundAt;
        bytes14 walletKey;
        uint64 walletBoundAt;
    }

    IMarketRegistry public immutable marketRegistry;
    ProjectRegistry public immutable projectRegistry;

    uint16 public maxCombinedBps = 2_000;

    bytes14[] private _channelKeys;
    mapping(bytes14 => Channel) public channels;
    mapping(bytes14 => string) public channelSlugs;

    mapping(address => AccountBinding) public bindings;
    mapping(address => uint256) public nonces;

    struct PendingSlot {
        uint248 amount;
        bool queued;
    }

    // Perp fee routers / distributors: unfunded book entries until `collect()` transfers USDC and calls `distributeSource`.
    // Keeping `queued = true` (non-zero storage word) across sweeps reduces subsequent trade callbacks from 22.1k SSTORE_SET to 5k SSTORE_RESET.
    mapping(address => mapping(address => mapping(bytes14 => PendingSlot))) private _perpSlots;
    mapping(address => mapping(address => uint256)) public perpPendingTotal;
    mapping(address => mapping(address => bytes14[])) private _perpActiveKeys;

    // Curve pools: funded escrow held here during trades and distributed to channel `payout` addresses on `flushSource`
    mapping(address => mapping(address => mapping(bytes14 => uint256))) public curveEscrowed;
    mapping(address => mapping(address => uint256)) public curveEscrowedTotal;
    mapping(address => mapping(address => bytes14[])) private _curveActiveKeys;
    mapping(address => mapping(address => mapping(bytes14 => bool))) private _curveKeyQueued;

    // Global custody invariants per asset: balance(asset) >= totalEscrowed[asset] + totalFallback[asset]
    mapping(address => uint256) public totalEscrowed;
    mapping(address => uint256) public totalFallback;
    mapping(bytes14 => mapping(address => uint256)) public fallbackClaimable;
    mapping(bytes14 => mapping(address => uint256)) public totalDistributed;

    event ChannelUpserted(
        bytes14 indexed channelKey,
        string slug,
        address indexed payout,
        uint16 perpBps,
        uint16 memeBps,
        uint8 kind,
        uint32 windowSeconds,
        bool enabled
    );
    event MaxCombinedBpsSet(uint16 previousBps, uint16 currentBps);
    event AccountChannelBound(
        address indexed account,
        bytes14 indexed trafficKey,
        bytes14 indexed walletKey,
        address caller
    );
    event ChannelFeeAccrued(
        address indexed source,
        address indexed trader,
        bytes14 indexed channelKey,
        uint8 role,
        address asset,
        uint256 grossFee,
        uint256 rebateAmount
    );
    event ChannelRebateDistributed(
        address indexed source,
        bytes14 indexed channelKey,
        address indexed payout,
        address asset,
        uint256 amount
    );
    event ChannelRebateQueued(
        address indexed source,
        bytes14 indexed channelKey,
        address indexed payout,
        address asset,
        uint256 amount
    );
    event FallbackRebateClaimed(
        bytes14 indexed channelKey,
        address indexed asset,
        address indexed to,
        uint256 amount
    );

    constructor(address governance, IMarketRegistry marketRegistry_, ProjectRegistry projectRegistry_) Ownable() {
        if (
            governance == address(0) || address(marketRegistry_) == address(0) || address(projectRegistry_) == address(0)
        ) revert Invalid();
        marketRegistry = marketRegistry_;
        projectRegistry = projectRegistry_;
        _transferOwnership(governance);
    }

    receive() external payable {}

    function renounceOwnership() public view override onlyOwner {
        revert Invalid();
    }

    // -------------------------------------------------------------------------
    // Pure Tag & Key Helpers
    // -------------------------------------------------------------------------

    function channelKeyOf(string calldata slug) public pure override returns (bytes14) {
        if (bytes(slug).length == 0) return bytes14(0);
        return bytes14(keccak256(bytes(slug)));
    }

    function packChannelTag(bytes14 trafficKey, bytes14 walletKey) public pure override returns (bytes32) {
        if (trafficKey == bytes14(0) && walletKey == bytes14(0)) return bytes32(0);
        return bytes32(CHANNEL_TAG_MAGIC) | (bytes32(trafficKey) >> 32) | (bytes32(walletKey) >> 144);
    }

    function unpackChannelTag(bytes32 tag)
        public
        pure
        override
        returns (bool valid, bytes14 trafficKey, bytes14 walletKey)
    {
        if (bytes4(tag) != CHANNEL_TAG_MAGIC) return (false, bytes14(0), bytes14(0));
        trafficKey = bytes14(tag << 32);
        walletKey = bytes14(tag << 144);
        valid = (trafficKey != bytes14(0) || walletKey != bytes14(0));
    }

    function channelCount() external view returns (uint256) {
        return _channelKeys.length;
    }

    function channelKeys() external view returns (bytes14[] memory) {
        return _channelKeys;
    }

    // -------------------------------------------------------------------------
    // Governance (Safe Multisig / ConfigTimelockController)
    // -------------------------------------------------------------------------

    function setMaxCombinedBps(uint16 nextBps) external onlyOwner {
        if (nextBps == 0 || nextBps > HARD_MAX_COMBINED_BPS) revert Invalid();
        uint16 prev = maxCombinedBps;
        maxCombinedBps = nextBps;
        emit MaxCombinedBpsSet(prev, nextBps);
    }

    function upsertChannel(
        string calldata slug,
        address payout,
        uint16 perpBps,
        uint16 memeBps,
        uint8 kind,
        uint32 windowSeconds,
        bool enabled
    ) external onlyOwner returns (bytes14 key) {
        return _upsertChannel(slug, payout, perpBps, memeBps, kind, windowSeconds, enabled);
    }

    function upsertChannelsBatch(ChannelInput[] calldata list) external onlyOwner {
        for (uint256 i; i < list.length; ++i) {
            ChannelInput calldata item = list[i];
            _upsertChannel(
                item.slug,
                item.payout,
                item.perpBps,
                item.memeBps,
                item.kind,
                item.windowSeconds,
                item.enabled
            );
        }
    }

    function _upsertChannel(
        string calldata slug,
        address payout,
        uint16 perpBps,
        uint16 memeBps,
        uint8 kind,
        uint32 windowSeconds,
        bool enabled
    ) private returns (bytes14 key) {
        if (bytes(slug).length == 0 || bytes(slug).length > 48) revert Invalid();
        key = channelKeyOf(slug);
        if (key == bytes14(0)) revert Invalid();
        if (kind < KIND_WALLET || kind > KIND_HYBRID) revert Invalid();
        if (perpBps > MAX_SINGLE_CHANNEL_BPS || memeBps > MAX_SINGLE_CHANNEL_BPS) revert Invalid();
        if (enabled && payout == address(0)) revert Invalid();

        Channel storage cfg = channels[key];
        if (!cfg.exists) {
            if (_channelKeys.length >= MAX_CHANNELS) revert ChannelLimitReached();
            cfg.exists = true;
            _channelKeys.push(key);
            channelSlugs[key] = slug;
        }
        cfg.payout = payout;
        cfg.perpBps = perpBps;
        cfg.memeBps = memeBps;
        cfg.kind = kind;
        cfg.windowSeconds = windowSeconds;
        cfg.enabled = enabled;

        emit ChannelUpserted(key, slug, payout, perpBps, memeBps, kind, windowSeconds, enabled);
    }

    // -------------------------------------------------------------------------
    // EIP-712 Cryptographic Account Binding
    // -------------------------------------------------------------------------

    function domainSeparator() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    function getBindDigest(
        address account,
        bytes14 trafficKey,
        bytes14 walletKey,
        uint256 nonce,
        uint256 deadline
    ) public view returns (bytes32) {
        return
            ECDSA.toTypedDataHash(
                domainSeparator(),
                keccak256(abi.encode(BIND_CHANNEL_TYPEHASH, account, trafficKey, walletKey, nonce, deadline))
            );
    }

    function bindChannel(bytes14 trafficKey, bytes14 walletKey) external {
        _bindAccount(msg.sender, trafficKey, walletKey, msg.sender);
    }

    function bindChannelBySig(
        address account,
        bytes14 trafficKey,
        bytes14 walletKey,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) external {
        if (account == address(0)) revert Invalid();
        if (block.timestamp > deadline) revert SignatureExpired(deadline);
        uint256 expected = nonces[account];
        if (nonce != expected) revert BadNonce(expected, nonce);
        address signer = ECDSA.recover(getBindDigest(account, trafficKey, walletKey, nonce, deadline), signature);
        if (signer != account) revert BadSignature();
        nonces[account] = expected + 1;
        _bindAccount(account, trafficKey, walletKey, msg.sender);
    }

    function _bindAccount(address account, bytes14 trafficKey, bytes14 walletKey, address caller) private {
        AccountBinding storage b = bindings[account];
        bool changed;

        if (trafficKey != bytes14(0) && _allowsRole(trafficKey, ROLE_TRAFFIC)) {
            if (_slotWritable(b.trafficKey, b.trafficBoundAt) || b.trafficKey == trafficKey) {
                b.trafficKey = trafficKey;
                b.trafficBoundAt = uint64(block.timestamp);
                changed = true;
            }
        }
        if (walletKey != bytes14(0) && _allowsRole(walletKey, ROLE_WALLET)) {
            if (_slotWritable(b.walletKey, b.walletBoundAt) || b.walletKey == walletKey) {
                b.walletKey = walletKey;
                b.walletBoundAt = uint64(block.timestamp);
                changed = true;
            }
        }
        if (changed) {
            emit AccountChannelBound(account, b.trafficKey, b.walletKey, caller);
        }
    }

    function _slotWritable(bytes14 currentKey, uint64 boundAt) private view returns (bool) {
        if (currentKey == bytes14(0) || boundAt == 0) return true;
        Channel storage cur = channels[currentKey];
        if (!cur.exists || !cur.enabled || cur.payout == address(0)) return true;
        if (cur.windowSeconds == 0) return false;
        return block.timestamp > uint256(boundAt) + uint256(cur.windowSeconds);
    }

    function _isBoundActive(bytes14 key, uint64 boundAt, uint8 role) private view returns (bool) {
        if (key == bytes14(0) || boundAt == 0 || !_allowsRole(key, role)) return false;
        Channel storage cfg = channels[key];
        if (cfg.windowSeconds == 0) return true;
        return block.timestamp <= uint256(boundAt) + uint256(cfg.windowSeconds);
    }

    function _allowsRole(bytes14 key, uint8 role) private view returns (bool) {
        Channel storage cfg = channels[key];
        if (!cfg.exists || !cfg.enabled || cfg.payout == address(0)) return false;
        if (role == ROLE_TRAFFIC) return cfg.kind == KIND_TRAFFIC || cfg.kind == KIND_HYBRID;
        return cfg.kind == KIND_WALLET || cfg.kind == KIND_HYBRID;
    }

    // -------------------------------------------------------------------------
    // Source Verification & Resolution
    // -------------------------------------------------------------------------

    function isAuthorizedPerpSource(address source) public view returns (bool) {
        if (source == address(0)) return false;
        address mkt = marketRegistry.marketOfModule(source);
        if (mkt == address(0)) return false;
        MarketModules memory m = marketRegistry.modules(mkt);
        return m.perpMarket == mkt && m.distributor == source;
    }

    function isAuthorizedCurveSource(address project, address source) public view returns (bool) {
        if (project == address(0) || source == address(0)) return false;
        return projectRegistry.curveOf(project) == source && projectRegistry.isFeeSource(project, source);
    }

    struct ResolvedSplit {
        bytes14 keyA;
        uint8 roleA;
        uint256 amtA;
        bytes14 keyB;
        uint8 roleB;
        uint256 amtB;
        bytes14 touchTraffic;
        bytes14 touchWallet;
    }

    function _resolveKeys(address trader, bytes32 channelTag, ResolvedSplit memory out)
        private
        view
        returns (bytes14 tKey, bytes14 wKey)
    {
        (bool validTag, bytes14 tagTraffic, bytes14 tagWallet) = unpackChannelTag(channelTag);
        AccountBinding storage b = bindings[trader];

        if (validTag && tagTraffic != bytes14(0) && _allowsRole(tagTraffic, ROLE_TRAFFIC)) {
            tKey = tagTraffic;
            if (_slotWritable(b.trafficKey, b.trafficBoundAt)) out.touchTraffic = tagTraffic;
        } else if (_isBoundActive(b.trafficKey, b.trafficBoundAt, ROLE_TRAFFIC)) {
            tKey = b.trafficKey;
        }

        if (validTag && tagWallet != bytes14(0) && _allowsRole(tagWallet, ROLE_WALLET)) {
            wKey = tagWallet;
            if (_slotWritable(b.walletKey, b.walletBoundAt)) out.touchWallet = tagWallet;
        } else if (_isBoundActive(b.walletKey, b.walletBoundAt, ROLE_WALLET)) {
            wKey = b.walletKey;
        }

        if (tKey != bytes14(0) && tKey == wKey) wKey = bytes14(0);
        if (tKey != bytes14(0) && channels[tKey].payout == trader) tKey = bytes14(0);
        if (wKey != bytes14(0) && channels[wKey].payout == trader) wKey = bytes14(0);
    }

    function _resolveSplit(
        address trader,
        bytes32 channelTag,
        uint256 fee,
        uint16 maxRoomBps,
        bool isPerp
    ) private view returns (ResolvedSplit memory out) {
        if (fee == 0 || maxRoomBps == 0 || trader == address(0)) return out;

        (bytes14 tKey, bytes14 wKey) = _resolveKeys(trader, channelTag, out);
        uint256 effA = tKey == bytes14(0) ? 0 : (isPerp ? channels[tKey].perpBps : channels[tKey].memeBps);
        uint256 effB = wKey == bytes14(0) ? 0 : (isPerp ? channels[wKey].perpBps : channels[wKey].memeBps);
        if (effA == 0) tKey = bytes14(0);
        if (effB == 0) wKey = bytes14(0);
        if (tKey == bytes14(0) && wKey == bytes14(0)) return out;

        uint256 capBps = maxCombinedBps < maxRoomBps ? maxCombinedBps : maxRoomBps;
        if (effA + effB > capBps) {
            uint256 sumBps = effA + effB;
            effA = (effA * capBps) / sumBps;
            effB = capBps - effA;
        }

        if (tKey != bytes14(0) && effA != 0) {
            out.keyA = tKey;
            out.roleA = ROLE_TRAFFIC;
            out.amtA = Math.mulDiv(fee, effA, BPS);
        }
        if (wKey != bytes14(0) && effB != 0) {
            if (out.keyA == bytes14(0)) {
                out.keyA = wKey;
                out.roleA = ROLE_WALLET;
                out.amtA = Math.mulDiv(fee, effB, BPS);
            } else {
                out.keyB = wKey;
                out.roleB = ROLE_WALLET;
                out.amtB = Math.mulDiv(fee, effB, BPS);
            }
        }
    }

    // -------------------------------------------------------------------------
    // Perp Fee Recording & Immediate Sweep Distribution
    // -------------------------------------------------------------------------

    function recordPerpFee(
        address trader,
        bytes32 channelTag,
        address asset,
        uint256 fee,
        uint16 maxRoomBps
    ) external override returns (uint256 rebate) {
        if (!isAuthorizedPerpSource(msg.sender)) revert Unauthorized();
        ResolvedSplit memory s = _resolveSplit(trader, channelTag, fee, maxRoomBps, true);
        if (s.touchTraffic != bytes14(0) || s.touchWallet != bytes14(0)) {
            _bindAccount(trader, s.touchTraffic, s.touchWallet, msg.sender);
        }
        rebate = s.amtA + s.amtB;
        if (rebate == 0) return 0;

        if (s.amtA != 0) {
            _queuePerp(msg.sender, asset, s.keyA, s.amtA);
            emit ChannelFeeAccrued(msg.sender, trader, s.keyA, s.roleA, asset, fee, s.amtA);
        }
        if (s.amtB != 0) {
            _queuePerp(msg.sender, asset, s.keyB, s.amtB);
            emit ChannelFeeAccrued(msg.sender, trader, s.keyB, s.roleB, asset, fee, s.amtB);
        }
        perpPendingTotal[msg.sender][asset] += rebate;
    }

    function perpPending(address source, address asset, bytes14 channelKey) external view returns (uint256) {
        return _perpSlots[source][asset][channelKey].amount;
    }

    function _queuePerp(address source, address asset, bytes14 key, uint256 amount) private {
        PendingSlot storage slot = _perpSlots[source][asset][key];
        if (!slot.queued) {
            slot.queued = true;
            _perpActiveKeys[source][asset].push(key);
        }
        slot.amount += uint248(amount);
    }

    /// @notice Called by `PerpFeeRouter` / `RevenueDistributor` immediately after transferring `fundedAmount` of `asset`
    /// during `collect()`. Distributes funds directly to each channel's `payout` address in the same transaction.
    function distributeSource(address asset, uint256 fundedAmount)
        external
        override
        nonReentrant
        returns (uint256 distributed)
    {
        if (!isAuthorizedPerpSource(msg.sender)) revert Unauthorized();
        if (fundedAmount == 0) return 0;

        uint256 unreserved = _unreservedBalance(asset);
        if (fundedAmount > unreserved) fundedAmount = unreserved;
        if (fundedAmount == 0) return 0;

        (bytes14[] memory activeCopy, uint256[] memory payouts) = _popPerpShares(msg.sender, asset, fundedAmount);
        for (uint256 i; i < activeCopy.length; ++i) {
            uint256 amt = payouts[i];
            if (amt == 0) continue;
            _pushOrQueue(msg.sender, activeCopy[i], asset, amt);
            distributed += amt;
        }
    }

    function _popPerpShares(address source, address asset, uint256 fundedAmount)
        private
        returns (bytes14[] memory activeCopy, uint256[] memory payouts)
    {
        bytes14[] storage keys = _perpActiveKeys[source][asset];
        uint256 len = keys.length;
        uint256 bookTotal = perpPendingTotal[source][asset];
        perpPendingTotal[source][asset] = 0;

        if (len == 0 || bookTotal == 0) {
            for (uint256 i; i < len; ++i) {
                _perpSlots[source][asset][keys[i]].amount = 0;
            }
            return (new bytes14[](0), new uint256[](0));
        }

        activeCopy = new bytes14[](len);
        payouts = new uint256[](len);
        uint256 remaining = fundedAmount;
        uint256 lastIdx = type(uint256).max;

        for (uint256 i; i < len; ++i) {
            bytes14 k = keys[i];
            activeCopy[i] = k;
            PendingSlot storage slot = _perpSlots[source][asset][k];
            uint256 owed = slot.amount;
            if (owed == 0) continue;
            slot.amount = 0;
            lastIdx = i;
            uint256 share = fundedAmount >= bookTotal ? owed : Math.mulDiv(fundedAmount, owed, bookTotal);
            if (share > remaining) share = remaining;
            payouts[i] = share;
            remaining -= share;
        }

        if (remaining != 0 && lastIdx != type(uint256).max) {
            payouts[lastIdx] += remaining;
        }
    }

    // -------------------------------------------------------------------------
    // Bonding Curve Escrow & Sweep Flush
    // -------------------------------------------------------------------------

    function quoteCurveRebate(
        address project,
        address trader,
        bytes32 channelTag,
        uint256 fee,
        uint16 maxRoomBps
    ) external view override returns (uint256 totalRebate) {
        if (!isAuthorizedCurveSource(project, msg.sender)) return 0;
        ResolvedSplit memory s = _resolveSplit(trader, channelTag, fee, maxRoomBps, false);
        return s.amtA + s.amtB;
    }

    function accrueCurveFee(
        address project,
        address trader,
        bytes32 channelTag,
        address asset,
        uint256 fee,
        uint16 maxRoomBps
    ) external payable override nonReentrant returns (uint256 accrued) {
        if (!isAuthorizedCurveSource(project, msg.sender)) revert Unauthorized();
        if (asset == address(0)) {
            if (msg.value == 0) return 0;
        } else if (msg.value != 0) {
            revert Invalid();
        }

        ResolvedSplit memory s = _resolveSplit(trader, channelTag, fee, maxRoomBps, false);
        if (s.touchTraffic != bytes14(0) || s.touchWallet != bytes14(0)) {
            _bindAccount(trader, s.touchTraffic, s.touchWallet, msg.sender);
        }
        uint256 wanted = s.amtA + s.amtB;
        uint256 available = asset == address(0) ? msg.value : _unreservedBalance(asset);
        if (wanted == 0 || available == 0) return 0;
        accrued = wanted < available ? wanted : available;

        uint256 amtA = s.amtA;
        uint256 amtB = s.amtB;
        if (accrued < wanted) {
            amtA = Math.mulDiv(accrued, s.amtA, wanted);
            amtB = accrued - amtA;
        }

        if (amtA != 0 && s.keyA != bytes14(0)) {
            _queueCurve(msg.sender, asset, s.keyA, amtA);
            emit ChannelFeeAccrued(msg.sender, trader, s.keyA, s.roleA, asset, fee, amtA);
        }
        if (amtB != 0 && s.keyB != bytes14(0)) {
            _queueCurve(msg.sender, asset, s.keyB, amtB);
            emit ChannelFeeAccrued(msg.sender, trader, s.keyB, s.roleB, asset, fee, amtB);
        }
        curveEscrowedTotal[msg.sender][asset] += accrued;
        totalEscrowed[asset] += accrued;
    }

    function _queueCurve(address source, address asset, bytes14 key, uint256 amount) private {
        if (!_curveKeyQueued[source][asset][key]) {
            _curveKeyQueued[source][asset][key] = true;
            _curveActiveKeys[source][asset].push(key);
        }
        curveEscrowed[source][asset][key] += amount;
    }

    function flushSource(address asset) external override nonReentrant returns (uint256 distributed) {
        return _flushCurveSource(msg.sender, asset);
    }

    function flushSourceFor(address source, address asset)
        external
        override
        nonReentrant
        returns (uint256 distributed)
    {
        return _flushCurveSource(source, asset);
    }

    function _flushCurveSource(address source, address asset) private returns (uint256 distributed) {
        uint256 total = curveEscrowedTotal[source][asset];
        bytes14[] storage keys = _curveActiveKeys[source][asset];
        uint256 len = keys.length;
        if (total == 0 || len == 0) return 0;

        curveEscrowedTotal[source][asset] = 0;
        totalEscrowed[asset] -= total;

        bytes14[] memory activeCopy = new bytes14[](len);
        uint256[] memory amounts = new uint256[](len);
        for (uint256 i; i < len; ++i) {
            bytes14 k = keys[i];
            activeCopy[i] = k;
            amounts[i] = curveEscrowed[source][asset][k];
            curveEscrowed[source][asset][k] = 0;
            _curveKeyQueued[source][asset][k] = false;
        }
        delete _curveActiveKeys[source][asset];

        for (uint256 i; i < len; ++i) {
            uint256 amt = amounts[i];
            if (amt == 0) continue;
            _pushOrQueue(source, activeCopy[i], asset, amt);
            distributed += amt;
        }
    }

    // -------------------------------------------------------------------------
    // Safe Non-Blocking Payout & Fallback Claim
    // -------------------------------------------------------------------------

    function _pushOrQueue(address source, bytes14 channelKey, address asset, uint256 amount) private {
        address to = channels[channelKey].payout;
        if (to != address(0) && _trySend(asset, to, amount)) {
            totalDistributed[channelKey][asset] += amount;
            emit ChannelRebateDistributed(source, channelKey, to, asset, amount);
            return;
        }
        fallbackClaimable[channelKey][asset] += amount;
        totalFallback[asset] += amount;
        emit ChannelRebateQueued(source, channelKey, to, asset, amount);
    }

    function _trySend(address asset, address to, uint256 amount) private returns (bool) {
        if (asset == address(0)) {
            if (address(this).balance < amount) return false;
            (bool ok,) = to.call{value: amount, gas: NATIVE_PUSH_GAS}("");
            return ok;
        }
        uint256 balBefore = IERC20(asset).balanceOf(address(this));
        if (balBefore < amount) return false;
        (bool okCall, bytes memory ret) =
            asset.call{gas: ERC20_PUSH_GAS}(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        if (!okCall) return false;
        if (ret.length != 0 && (ret.length < 32 || !abi.decode(ret, (bool)))) return false;
        return IERC20(asset).balanceOf(address(this)) + amount == balBefore;
    }

    function claimFallback(bytes14 channelKey, address asset, address to) external nonReentrant returns (uint256 amount) {
        address payout = channels[channelKey].payout;
        if (msg.sender != payout && msg.sender != owner()) revert Unauthorized();
        if (to == address(0)) to = payout;
        if (to == address(0)) revert Invalid();
        amount = fallbackClaimable[channelKey][asset];
        if (amount == 0) revert NothingToClaim();

        fallbackClaimable[channelKey][asset] = 0;
        totalFallback[asset] -= amount;
        if (!_trySend(asset, to, amount)) revert TransferFailed();
        totalDistributed[channelKey][asset] += amount;
        emit FallbackRebateClaimed(channelKey, asset, to, amount);
    }

    function sweepUnallocated(address asset, address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0) || to == address(this) || amount == 0) revert Invalid();
        uint256 unreserved = _unreservedBalance(asset);
        if (amount > unreserved) revert Invalid();
        if (!_trySend(asset, to, amount)) revert TransferFailed();
    }

    function _unreservedBalance(address asset) private view returns (uint256) {
        uint256 bal = asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
        uint256 reserved = totalEscrowed[asset] + totalFallback[asset];
        return bal > reserved ? bal - reserved : 0;
    }
}
