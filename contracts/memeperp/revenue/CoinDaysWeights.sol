// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.24;

import {ITokenObserver} from "../interfaces/ITokenObserver.sol";

interface ILaunchFactoryToken {
    function launchFactory() external view returns (address);
}

interface ILaunchFactoryPerp {
    function perpFactory() external view returns (address);
}

interface ICoinDaysRevenueReg {
    function registry() external view returns (address);
}

interface IProjectRegistryOwner {
    function owner() external view returns (address);
}

interface IERC20Balance {
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
}

interface ILossMiningOnSell {
    function onTokenSoldWithHeld(address account, uint256 preSellNonFlash) external;
    function onTokenSold(address account) external;
}

/// @notice 7-day 1.2x daily incremental compounding coin-day weight engine (zero Fenwick tree).
/// @dev Each incoming batch `(amount, entryTimestamp)` accrues independently up to `maxDuration` (default 7 days),
/// divided into `NUM_SLOTS = 56` sub-slots (8 sub-slots per day = 3h per slot at 7 days).
/// Cumulative daily multipliers (`1e6` scale):
///   Day 0 (at buy): 0
///   Day 1: 1.000000x (1_000_000)
///   Day 2: 2.200000x (1 + 1 * 1.2)
///   Day 3: 3.640000x (2.2 + 1.2 * 1.2)
///   Day 4: 5.368000x (3.64 + 1.44 * 1.2)
///   Day 5: 7.441600x
///   Day 6: 9.929920x
///   Day 7+ (cap): 12.915904x (12_915_904)
/// Any nonzero outbound transfer or sell by a non-excluded holder resets 100% of that holder's accumulated weight
/// to 0 (restarting the remaining balance from the current timestamp) and triggers `_onHolderOutbound` in the unified
/// per-project contract (or bound LossMining fallback).
contract CoinDaysWeights is ITokenObserver {
    error InvalidWeightSnapshot();
    error Unauthorized();

    uint256 public constant DEFAULT_MAX_DURATION = 7 days;
    uint256 public constant CAP_DAYS = 7;
    uint256 public constant SLOTS_PER_DAY = 8;
    uint256 public constant NUM_SLOTS = 56; // 7 days * 8 slots/day; active ages 0..56 (57 <= 64 bits)
    uint256 public constant BASE_MULTIPLIER_E6 = 1_000_000;
    uint256 public constant MAX_MULTIPLIER_E6 = 12_915_904;
    uint256 internal constant D0_SLOT_E6 = 125_000; // 1_000_000 / 8

    /// @dev Deploy-time cap window (seconds); immutable so every per-project clone shares it.
    uint64 public immutable maxDuration;
    uint64 public immutable slotSeconds;

    address public token;
    address public revenue;
    address public lossMining;

    struct Bucket {
        uint128 amt;
        uint128 offsetVal; // sum(amt_i * (t0_i - slot * slotSeconds))
    }

    struct UserState {
        uint128 balance;
        uint128 maturedBal;
        uint64 headSlot;
        uint64 ringMask;
        uint64 cycleStart;
        uint64 firstSnap; // 0 = never held; else 1-based snapshot id of first positive balance
        uint64 activeFromSnap; // 0 treated as 1: earliest snapshot id covered by live state
    }

    struct FrozenCheckpoint {
        uint48 fromSnap;
        uint48 upToSnap;
        uint24 bucketStart;
        uint8 bucketCount;
        uint128 maturedBal;
    }

    struct FrozenBucket {
        uint32 slot;
        uint104 amt;
        uint120 offsetVal;
    }

    struct Snapshot {
        uint64 at;
        uint256 totalWeight;
    }

    struct InboundGuard {
        uint64 at;
        uint192 amount;
    }

    mapping(address => bool) public excluded;
    mapping(address => InboundGuard) internal _inboundGuard;
    mapping(address => UserState) internal _users;
    mapping(address => mapping(uint256 => Bucket)) internal _userBuckets;
    mapping(address => FrozenCheckpoint[]) internal _history;
    mapping(address => FrozenBucket[]) internal _frozenBuckets;

    mapping(uint64 => Snapshot) public snapshots;
    uint64 public snapshotCount;
    uint256 public eligibleSupply;

    uint128 internal _globalMaturedBal;
    uint64 internal _globalHeadSlot;
    uint64 internal _globalRingMask;
    Bucket[64] internal _globalBuckets;

    event WeightSnapshot(uint64 indexed id, uint64 at, uint256 totalWeight);
    event ExcludedSet(address indexed account, bool excluded);

    constructor(uint64 maxDuration_) {
        if (maxDuration_ < 1 hours || maxDuration_ > 365 days) revert InvalidWeightSnapshot();
        maxDuration = maxDuration_;
        slotSeconds = uint64(maxDuration_ / NUM_SLOTS);
        // Lock the implementation contract itself against `initialize` while leaving `token` free for child harnesses.
        revenue = msg.sender;
    }

    /// @notice Backward-compatible alias for `maxDuration` used by existing off-chain readers.
    function bonusDuration() external view returns (uint64) {
        return maxDuration;
    }

    /// @notice Weight of 1 token wei after holding 1 full day (`1.0x` base unit).
    function unitWeight() external view returns (uint256) {
        uint256 p = slotSeconds;
        return BASE_MULTIPLIER_E6 * p * p;
    }

    function weightRulesVersion() external pure returns (uint256) {
        return 5;
    }

    /// @notice One-time observer setup on a project's clone (supports both fresh clones and unified mining+observer clones).
    function initialize(address token_, address module, address[] memory system) external {
        if (msg.sender != module || revenue != address(0) || token_ == address(0) || module == address(0)) {
            revert InvalidWeightSnapshot();
        }
        if (token != address(0) && token != token_) revert InvalidWeightSnapshot();
        uint256 maxSup = uint256(type(uint120).max) / slotSeconds;
        if (maxSup > type(uint104).max) maxSup = type(uint104).max;
        if (IERC20Balance(token_).totalSupply() > maxSup) revert InvalidWeightSnapshot();
        token = token_;
        revenue = module;
        _globalHeadSlot = uint64(block.timestamp / slotSeconds);
        excluded[address(0)] = true;
        excluded[address(0xdead)] = true;
        excluded[address(this)] = true;
        excluded[token_] = true;
        excluded[module] = true;
        for (uint256 i; i < system.length; ++i) {
            excluded[system[i]] = true;
        }
    }

    function _dayCumE6(uint256 dayIdx) internal pure returns (uint256) {
        if (dayIdx == 0) return 0;
        if (dayIdx == 1) return 1_000_000;
        if (dayIdx == 2) return 2_200_000;
        if (dayIdx == 3) return 3_640_000;
        if (dayIdx == 4) return 5_368_000;
        if (dayIdx == 5) return 7_441_600;
        if (dayIdx == 6) return 9_929_920;
        return MAX_MULTIPLIER_E6;
    }

    function _ctz64(uint64 x) internal pure returns (uint256 n) {
        unchecked {
            if (x & 0xffffffff == 0) {
                n += 32;
                x >>= 32;
            }
            if (x & 0xffff == 0) {
                n += 16;
                x >>= 16;
            }
            if (x & 0xff == 0) {
                n += 8;
                x >>= 8;
            }
            if (x & 0xf == 0) {
                n += 4;
                x >>= 4;
            }
            if (x & 0x3 == 0) {
                n += 2;
                x >>= 2;
            }
            if (x & 0x1 == 0) {
                n += 1;
            }
        }
    }

    function _bucketWeight(uint256 k, uint256 alpha, uint256 p, uint256 amt, uint256 offsetVal)
        internal
        pure
        returns (uint256)
    {
        if (amt == 0) return 0;
        unchecked {
            if (k == 0) {
                uint256 prod = amt * alpha;
                return prod > offsetVal ? D0_SLOT_E6 * p * (prod - offsetVal) : 0;
            }
            if (k < NUM_SLOTS) {
                uint256 dayIdx = k >> 3;
                uint256 m0 = _dayCumE6(dayIdx);
                uint256 dSlot = (_dayCumE6(dayIdx + 1) - m0) >> 3;
                uint256 mSlot = m0 + dSlot * (k & 7);
                return amt * p * (mSlot * p + dSlot * alpha) - D0_SLOT_E6 * p * offsetVal;
            }
            if (k == NUM_SLOTS) {
                return amt * (MAX_MULTIPLIER_E6 * p * p) - D0_SLOT_E6 * (p - alpha) * offsetVal;
            }
            return amt * (MAX_MULTIPLIER_E6 * p * p);
        }
    }

    function _advanceGlobal(uint64 curSlot) internal {
        uint64 head = _globalHeadSlot;
        if (curSlot <= head) return;
        uint64 mask = _globalRingMask;
        uint64 newMask = mask;
        uint128 addMatured;
        unchecked {
            while (mask != 0) {
                uint256 idx = _ctz64(mask);
                mask &= mask - 1;
                uint256 ageAtHead = ((uint256(head) & 63) + 64 - idx) & 63;
                uint256 s = uint256(head) - ageAtHead;
                if (uint256(curSlot) - s >= NUM_SLOTS + 1) {
                    addMatured += _globalBuckets[idx].amt;
                    delete _globalBuckets[idx];
                    newMask &= ~(uint64(1) << uint64(idx));
                }
            }
            if (addMatured != 0) _globalMaturedBal += addMatured;
        }
        if (newMask != _globalRingMask) _globalRingMask = newMask;
        _globalHeadSlot = curSlot;
    }

    function _advanceUser(address account, UserState storage u, uint64 curSlot) internal {
        uint64 head = u.headSlot;
        if (curSlot <= head) return;
        uint64 mask = u.ringMask;
        uint64 newMask = mask;
        uint128 addMatured;
        mapping(uint256 => Bucket) storage ubMap = _userBuckets[account];
        unchecked {
            while (mask != 0) {
                uint256 idx = _ctz64(mask);
                mask &= mask - 1;
                uint256 ageAtHead = ((uint256(head) & 63) + 64 - idx) & 63;
                uint256 s = uint256(head) - ageAtHead;
                if (uint256(curSlot) - s >= NUM_SLOTS + 1) {
                    addMatured += ubMap[idx].amt;
                    delete ubMap[idx];
                    newMask &= ~(uint64(1) << uint64(idx));
                }
            }
            if (addMatured != 0) u.maturedBal += addMatured;
        }
        u.ringMask = newMask;
        u.headSlot = curSlot;
    }

    function _checkpointBeforeMutate(address account, UserState storage u) internal {
        uint64 sc = snapshotCount;
        uint64 fromSnap = u.activeFromSnap == 0 ? 1 : u.activeFromSnap;
        if (sc < fromSnap) return;
        if (u.balance != 0) {
            FrozenBucket[] storage fb = _frozenBuckets[account];
            uint24 startIdx = uint24(fb.length);
            uint8 count;
            uint64 mask = u.ringMask;
            uint64 head = u.headSlot;
            mapping(uint256 => Bucket) storage ubMap = _userBuckets[account];
            unchecked {
                while (mask != 0) {
                    uint256 idx = _ctz64(mask);
                    mask &= mask - 1;
                    uint256 ageAtHead = ((uint256(head) & 63) + 64 - idx) & 63;
                    uint256 s = uint256(head) - ageAtHead;
                    Bucket memory b = ubMap[idx];
                    if (b.amt != 0) {
                        fb.push(FrozenBucket({slot: uint32(s), amt: uint104(b.amt), offsetVal: uint120(b.offsetVal)}));
                        ++count;
                    }
                }
            }
            _history[account].push(
                FrozenCheckpoint({
                    fromSnap: uint48(fromSnap),
                    upToSnap: uint48(sc),
                    bucketStart: startIdx,
                    bucketCount: count,
                    maturedBal: u.maturedBal
                })
            );
        }
        u.activeFromSnap = sc + 1;
    }

    function _removeUserFromGlobal(address account, UserState storage u, uint64 curSlot) internal {
        unchecked {
            if (u.maturedBal != 0) {
                _globalMaturedBal -= u.maturedBal;
                u.maturedBal = 0;
            }
            uint64 mask = u.ringMask;
            uint64 head = u.headSlot;
            mapping(uint256 => Bucket) storage ubMap = _userBuckets[account];
            uint64 gMask = _globalRingMask;
            while (mask != 0) {
                uint256 idx = _ctz64(mask);
                mask &= mask - 1;
                Bucket memory ub = ubMap[idx];
                delete ubMap[idx];
                uint256 ageAtHead = ((uint256(head) & 63) + 64 - idx) & 63;
                uint256 s = uint256(head) - ageAtHead;
                if (uint256(curSlot) - s >= NUM_SLOTS + 1) {
                    _globalMaturedBal -= ub.amt;
                } else {
                    Bucket storage gb = _globalBuckets[idx];
                    gb.amt -= ub.amt;
                    gb.offsetVal -= ub.offsetVal;
                    if (gb.amt == 0) gMask &= ~(uint64(1) << uint64(idx));
                }
            }
            if (gMask != _globalRingMask) _globalRingMask = gMask;
            u.ringMask = 0;
            u.headSlot = curSlot;
        }
    }

    function _creditSlot(address account, UserState storage u, uint64 curSlot, uint256 amount, uint256 alpha) internal {
        uint256 idx = uint256(curSlot) & 63;
        uint128 amt128 = uint128(amount);
        uint128 off128 = uint128(amount * alpha);
        uint64 bit = uint64(1) << uint64(idx);
        unchecked {
            Bucket storage ub = _userBuckets[account][idx];
            ub.amt += amt128;
            ub.offsetVal += off128;
            u.ringMask |= bit;

            Bucket storage gb = _globalBuckets[idx];
            gb.amt += amt128;
            gb.offsetVal += off128;
            _globalRingMask |= bit;
        }
    }

    function _launchFactory() private view returns (address) {
        try ILaunchFactoryToken(token).launchFactory() returns (address lf) {
            return lf;
        } catch {
            return address(0);
        }
    }

    function _excludeAccount(address account) internal {
        uint256 nowTs = block.timestamp;
        uint64 curSlot = uint64(nowTs / slotSeconds);
        _advanceGlobal(curSlot);
        UserState storage u = _users[account];
        _checkpointBeforeMutate(account, u);
        if (u.balance != 0) {
            _removeUserFromGlobal(account, u, curSlot);
            eligibleSupply -= u.balance;
            u.balance = 0;
            u.cycleStart = 0;
        }
        excluded[account] = true;
        emit ExcludedSet(account, true);
    }

    /// @dev Automatically detects and excludes any AMM LP pool holding `token` (Pancake V2 Pair / V3 Pool).
    function _isTokenPool(address account) internal view returns (bool) {
        uint256 size = account.code.length;
        if (size == 0) return false;
        if (size == 23) {
            uint256 word;
            assembly ("memory-safe") {
                extcodecopy(account, 0, 0, 23)
                word := mload(0)
            }
            if (word >> 232 == 0xef0100) return false;
        }
        address tok = token;
        address t0;
        address t1;
        bool ok;
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, 0x0dfe168100000000000000000000000000000000000000000000000000000000) // token0()
            if staticcall(15000, account, m, 0x04, m, 0x20) {
                if eq(returndatasize(), 0x20) {
                    let u0 := mload(m)
                    if iszero(shr(160, u0)) {
                        t0 := u0
                        mstore(m, 0xd21220a700000000000000000000000000000000000000000000000000000000) // token1()
                        if staticcall(15000, account, m, 0x04, m, 0x20) {
                            if eq(returndatasize(), 0x20) {
                                let u1 := mload(m)
                                if iszero(shr(160, u1)) {
                                    t1 := u1
                                    ok := 1
                                }
                            }
                        }
                    }
                }
            }
        }
        return ok && t0 != address(0) && t1 != address(0) && t0 != t1 && (t0 == tok || t1 == tok);
    }

    function setExcluded(address account, bool excluded_) external {
        if (msg.sender != revenue && msg.sender != _launchFactory()) revert Unauthorized();
        if (excluded_ && excluded[account]) return;
        if (
            account == address(0) || account == address(0xdead) || account == address(this) || account == token
                || account == revenue
        ) {
            revert InvalidWeightSnapshot();
        }
        if (excluded[account] == excluded_) return;
        if (excluded_) {
            _excludeAccount(account);
        } else {
            uint256 nowTs = block.timestamp;
            uint256 p = slotSeconds;
            uint64 curSlot = uint64(nowTs / p);
            uint256 alpha = nowTs - uint256(curSlot) * p;
            _advanceGlobal(curSlot);
            UserState storage u = _users[account];
            _checkpointBeforeMutate(account, u);
            excluded[account] = false;
            uint256 bal = IERC20Balance(token).balanceOf(account);
            u.balance = uint128(bal);
            u.maturedBal = 0;
            u.headSlot = curSlot;
            u.ringMask = 0;
            if (bal != 0) {
                u.cycleStart = uint64(nowTs);
                if (u.firstSnap == 0) u.firstSnap = snapshotCount + 1;
                _creditSlot(account, u, curSlot, bal, alpha);
                eligibleSupply += bal;
            } else {
                u.cycleStart = 0;
            }
            emit ExcludedSet(account, false);
        }
    }

    /// @notice Permissionlessly excludes an account once token-pair code is deployed at its address (CREATE2 pre-fund defense).
    function syncAccount(address account) external returns (bool) {
        if (revenue == address(0) || excluded[account] || !_isTokenPool(account)) return false;
        _excludeAccount(account);
        return true;
    }

    function isTokenPool(address account) external view returns (bool) {
        return _isTokenPool(account);
    }

    function cycleStartOf(address account) external view returns (uint64) {
        if (excluded[account]) return 0;
        UserState storage u = _users[account];
        return u.balance == 0 ? 0 : u.cycleStart;
    }

    function firstWeightSnapshot(address account) external view returns (uint64) {
        uint64 f = _users[account].firstSnap;
        return f == 0 ? snapshotCount + 1 : f;
    }

    function _evalLiveUser(address account, UserState storage u, uint256 timestamp) internal view returns (uint256 total) {
        uint256 p = slotSeconds;
        uint256 curSlot = timestamp / p;
        uint256 alpha = timestamp - curSlot * p;
        unchecked {
            if (u.maturedBal != 0) {
                total = uint256(u.maturedBal) * (MAX_MULTIPLIER_E6 * p * p);
            }
            uint64 mask = u.ringMask;
            uint256 head = u.headSlot;
            mapping(uint256 => Bucket) storage ubMap = _userBuckets[account];
            while (mask != 0) {
                uint256 idx = _ctz64(mask);
                mask &= mask - 1;
                uint256 ageAtHead = ((head & 63) + 64 - idx) & 63;
                uint256 s = head - ageAtHead;
                if (curSlot >= s) {
                    Bucket memory ub = ubMap[idx];
                    total += _bucketWeight(curSlot - s, alpha, p, ub.amt, ub.offsetVal);
                }
            }
        }
    }

    function currentWeight(address account) public view returns (uint256) {
        if (revenue == address(0) || excluded[account]) return 0;
        UserState storage u = _users[account];
        if (u.balance == 0) return 0;
        return _evalLiveUser(account, u, block.timestamp);
    }

    function _nonFlashBalanceInternal(address account) internal view returns (uint256) {
        if (excluded[account]) return 0;
        uint256 bal = _users[account].balance;
        if (bal == 0) return 0;
        InboundGuard memory g = _inboundGuard[account];
        if (g.at == block.timestamp) {
            return bal > g.amount ? bal - g.amount : 0;
        }
        return bal;
    }

    /// @notice Non-flash token balance excluding same-block inbound transfers, used for 1:1 LossMining coverage.
    function nonFlashBalance(address account) external view returns (uint256) {
        return _nonFlashBalanceInternal(account);
    }

    /// @notice Binds LossMining (in the unified per-project architecture `mining_ == address(this)`, requiring zero cross-contract calls).
    function bindLossMining(address mining_) external {
        if (!_canBindMining(msg.sender)) revert Unauthorized();
        if (mining_ != address(0) && lossMining == address(0)) {
            lossMining = mining_;
            if (!excluded[mining_]) {
                _excludeAccount(mining_);
            }
        }
    }

    function _canBindMining(address caller) private view returns (bool) {
        if (caller == revenue) return true;
        address lf = _launchFactory();
        if (lf != address(0)) {
            if (caller == lf) return true;
            try ILaunchFactoryPerp(lf).perpFactory() returns (address pf) {
                if (caller == pf) return true;
            } catch {}
        }
        try ICoinDaysRevenueReg(revenue).registry() returns (address reg) {
            if (reg != address(0)) {
                try IProjectRegistryOwner(reg).owner() returns (address own) {
                    if (caller == own) return true;
                } catch {}
            }
        } catch {}
        return false;
    }

    function totalWeight() public view returns (uint256 total) {
        if (revenue == address(0)) return 0;
        uint256 nowTs = block.timestamp;
        uint256 p = slotSeconds;
        uint256 curSlot = nowTs / p;
        uint256 alpha = nowTs - curSlot * p;
        unchecked {
            if (_globalMaturedBal != 0) {
                total = uint256(_globalMaturedBal) * (MAX_MULTIPLIER_E6 * p * p);
            }
            uint64 mask = _globalRingMask;
            uint256 head = _globalHeadSlot;
            while (mask != 0) {
                uint256 idx = _ctz64(mask);
                mask &= mask - 1;
                uint256 ageAtHead = ((head & 63) + 64 - idx) & 63;
                uint256 s = head - ageAtHead;
                if (curSlot >= s) {
                    Bucket memory gb = _globalBuckets[idx];
                    total += _bucketWeight(curSlot - s, alpha, p, gb.amt, gb.offsetVal);
                }
            }
        }
    }

    function snapshot() external returns (uint64 id, uint256 total) {
        if (msg.sender != revenue) revert InvalidWeightSnapshot();
        _advanceGlobal(uint64(block.timestamp / slotSeconds));
        total = totalWeight();
        if (total == 0) revert InvalidWeightSnapshot();
        id = ++snapshotCount;
        snapshots[id] = Snapshot(uint64(block.timestamp), total);
        emit WeightSnapshot(id, uint64(block.timestamp), total);
    }

    function weightAt(address account, uint64 id) external view returns (uint256 total) {
        if (id == 0 || id > snapshotCount) revert InvalidWeightSnapshot();
        uint256 snapTs = snapshots[id].at;
        UserState storage u = _users[account];
        uint64 fromSnap = u.activeFromSnap == 0 ? 1 : u.activeFromSnap;
        if (id >= fromSnap) {
            if (excluded[account] || u.balance == 0) return 0;
            return _evalLiveUser(account, u, snapTs);
        }
        FrozenCheckpoint[] storage h = _history[account];
        uint256 lo;
        uint256 hi = h.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) >> 1;
            if (h[mid].upToSnap < id) lo = mid + 1;
            else hi = mid;
        }
        if (lo >= h.length) return 0;
        FrozenCheckpoint memory cp = h[lo];
        if (id < cp.fromSnap) return 0;
        uint256 p = slotSeconds;
        uint256 curSlot = snapTs / p;
        uint256 alpha = snapTs - curSlot * p;
        unchecked {
            if (cp.maturedBal != 0) {
                total = uint256(cp.maturedBal) * (MAX_MULTIPLIER_E6 * p * p);
            }
            FrozenBucket[] storage fb = _frozenBuckets[account];
            uint256 end = uint256(cp.bucketStart) + uint256(cp.bucketCount);
            for (uint256 i = cp.bucketStart; i < end; ++i) {
                FrozenBucket memory b = fb[i];
                if (curSlot >= b.slot) {
                    total += _bucketWeight(curSlot - b.slot, alpha, p, b.amt, b.offsetVal);
                }
            }
        }
    }

    /// @dev Overridden in unified `LossMining` to slash unvested mining rewards in internal storage with zero external call.
    function _onHolderOutbound(address from, address to, uint256 preSellNonFlash) internal virtual {
        address mining = lossMining;
        if (mining != address(0) && mining != address(this) && from != mining && to != mining) {
            uint256 g0 = gasleft();
            if (g0 <= 100_000) revert InvalidWeightSnapshot();
            try ILossMiningOnSell(mining).onTokenSoldWithHeld(from, preSellNonFlash) {}
            catch {
                if (gasleft() * 32 < g0) revert InvalidWeightSnapshot();
                uint256 g1 = gasleft();
                try ILossMiningOnSell(mining).onTokenSold(from) {}
                catch {
                    if (gasleft() * 32 < g1) revert InvalidWeightSnapshot();
                }
            }
        }
    }

    function onBalanceChange(address from, address to, uint256 amount) external returns (bytes4) {
        if (msg.sender != token || revenue == address(0)) revert InvalidWeightSnapshot();
        if (from == to || amount == 0) return ITokenObserver.onBalanceChange.selector;

        uint256 nowTs = block.timestamp;
        uint256 p = slotSeconds;
        uint64 curSlot = uint64(nowTs / p);
        uint256 alpha = nowTs - uint256(curSlot) * p;
        _advanceGlobal(curSlot);

        if (!excluded[from] && _isTokenPool(from)) {
            _excludeAccount(from);
        }
        if (!excluded[from]) {
            UserState storage uf = _users[from];
            uint256 prevBal = uf.balance;
            InboundGuard memory fg = _inboundGuard[from];
            uint256 preSellNonFlash = fg.at == uint64(nowTs)
                ? (prevBal > fg.amount ? prevBal - fg.amount : 0)
                : prevBal;

            _checkpointBeforeMutate(from, uf);
            _removeUserFromGlobal(from, uf, curSlot);
            uint256 remBal = prevBal > amount ? prevBal - amount : 0;
            uint256 subSupply = prevBal - remBal;
            if (subSupply != 0) eligibleSupply -= subSupply;
            uf.balance = uint128(remBal);
            if (remBal != 0) {
                uf.cycleStart = uint64(nowTs);
                _creditSlot(from, uf, curSlot, remBal, alpha);
            } else {
                uf.cycleStart = 0;
            }
            _onHolderOutbound(from, to, preSellNonFlash);
        }

        if (!excluded[to] && _isTokenPool(to)) {
            _excludeAccount(to);
        }
        if (!excluded[to]) {
            InboundGuard memory g = _inboundGuard[to];
            uint256 nextSameBlock = g.at == uint64(nowTs) ? uint256(g.amount) + amount : amount;
            _inboundGuard[to] = InboundGuard(
                uint64(nowTs),
                nextSameBlock > type(uint192).max ? type(uint192).max : uint192(nextSameBlock)
            );
            UserState storage ut = _users[to];
            _checkpointBeforeMutate(to, ut);
            _advanceUser(to, ut, curSlot);
            uint256 prevToBal = ut.balance;
            if (prevToBal == 0) {
                ut.cycleStart = uint64(nowTs);
                if (ut.firstSnap == 0) ut.firstSnap = snapshotCount + 1;
            }
            ut.balance = uint128(prevToBal + amount);
            eligibleSupply += amount;
            _creditSlot(to, ut, curSlot, amount, alpha);
        }

        return ITokenObserver.onBalanceChange.selector;
    }
}
