// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IMarketRegistry} from "../interfaces/IMarketRegistry.sol";
import {MiningParams, MiningLimits} from "../interfaces/ILossMining.sol";
import {ITokenObserver} from "../interfaces/ITokenObserver.sol";
import {LossMiningBase} from "./LossMiningBase.sol";

interface ILaunchFactoryTokenOps {
    function launchFactory() external view returns (address);
}

interface ILaunchFactoryPerpOps {
    function perpFactory() external view returns (address);
}

interface ICoinDaysRevenueRegOps {
    function registry() external view returns (address);
}

interface IProjectRegistryOwnerOps {
    function owner() external view returns (address);
}

interface ILossMiningOnSellOps {
    function onTokenSoldWithHeld(address account, uint256 preSellNonFlash) external;
    function onTokenSold(address account) external;
}

/// @dev Delegatecall logic module deployed automatically in `LossMining`'s constructor.
/// Implements:
///   1) Full 7-day 1.2x compounding coin-days weight engine (`initialize(address,address,address[])`, `onBalanceChange`,
///      `currentWeight`, `totalWeight`, `snapshot`, `weightAt`, `setExcluded`, `syncAccount`, `bindLossMining`);
///   2) Atomic outbound-transfer / sell reset + internal 50% unvested LossMining slash;
///   3) Operator / keeper / warden administration (`addPhase`, `prepareNextPhase`, `contributeNextPhase`,
///      `sponsorCurrentPhase`, `setPhaseOperator`, `settleDay`, `settleDays`, `syncDaily`, `needsSync`, `voidDay`, `restoreDay`).
contract LossMiningOps is LossMiningBase {
    constructor(
        IMarketRegistry registry_,
        address oracle_,
        MiningParams memory p,
        address factory_,
        MiningLimits memory l,
        uint64 bonusDuration_
    ) LossMiningBase(registry_, oracle_, p, factory_, l, bonusDuration_) {}

    // =========================================================================
    // 7-day 1.2x Coin-Days Weight Engine
    // =========================================================================

    function _initObserver(address tok, address rev, address[] calldata system) private {
        if (
            _observerInitialized || _initialized || hasProject || _market == address(1) || _revenue != address(0)
                || tok == address(0) || rev == address(0) || (_token != address(0) && _token != tok)
        ) {
            revert InvalidWeightSnapshot();
        }
        uint256 maxSup = _min(uint256(type(uint104).max), uint256(type(uint120).max) / _slotSeconds);
        if (IERC20(tok).totalSupply() > maxSup) revert InvalidWeightSnapshot();
        _observerInitialized = true;
        _token = tok;
        _revenue = rev;
        _globalHeadSlot = uint64(block.timestamp / _slotSeconds);
        _excluded[address(0)] = true;
        _excluded[address(0xdead)] = true;
        _excluded[address(this)] = true;
        _excluded[tok] = true;
        _excluded[rev] = true;
        for (uint256 i; i < system.length; ++i) {
            _excluded[system[i]] = true;
        }
    }

    /// @notice Direct observer factory entrypoint when a project launches with LossMining but without CoinDaysDividend.
    function createTokenObserver(address[] calldata system) external returns (address) {
        _initObserver(msg.sender, address(this), system);
        return address(this);
    }

    function initialize(address token_, address module, address[] calldata system) external {
        if (msg.sender != module) revert InvalidWeightSnapshot();
        _initObserver(token_, module, system);
    }

    function _dayCumE6(uint256 dayIdx) private pure returns (uint256) {
        if (dayIdx == 0) return 0;
        if (dayIdx == 1) return 1_000_000;
        if (dayIdx == 2) return 2_200_000;
        if (dayIdx == 3) return 3_640_000;
        if (dayIdx == 4) return 5_368_000;
        if (dayIdx == 5) return 7_441_600;
        if (dayIdx == 6) return 9_929_920;
        return _MAX_MULTIPLIER_E6;
    }

    function _ctz64(uint64 x) private pure returns (uint256 n) {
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
        private
        pure
        returns (uint256)
    {
        if (amt == 0) return 0;
        unchecked {
            if (k == 0) {
                uint256 prod = amt * alpha;
                return prod > offsetVal ? _D0_SLOT_E6 * p * (prod - offsetVal) : 0;
            }
            if (k < _NUM_SLOTS) {
                uint256 dayIdx = k >> 3;
                uint256 m0 = _dayCumE6(dayIdx);
                uint256 dSlot = (_dayCumE6(dayIdx + 1) - m0) >> 3;
                uint256 mSlot = m0 + dSlot * (k & 7);
                return amt * p * (mSlot * p + dSlot * alpha) - _D0_SLOT_E6 * p * offsetVal;
            }
            if (k == _NUM_SLOTS) {
                return amt * (_MAX_MULTIPLIER_E6 * p * p) - _D0_SLOT_E6 * (p - alpha) * offsetVal;
            }
            return amt * (_MAX_MULTIPLIER_E6 * p * p);
        }
    }

    function _advanceGlobal(uint64 curSlot) private {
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
                if (uint256(curSlot) - s >= _NUM_SLOTS + 1) {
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

    function _advanceUser(address account, UserState storage u, uint64 curSlot) private {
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
                if (uint256(curSlot) - s >= _NUM_SLOTS + 1) {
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

    function _checkpointBeforeMutate(address account, UserState storage u) private {
        uint64 sc = _snapshotCount;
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

    function _removeUserFromGlobal(address account, UserState storage u, uint64 curSlot) private {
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
                if (uint256(curSlot) - s >= _NUM_SLOTS + 1) {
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

    function _creditSlot(address account, UserState storage u, uint64 curSlot, uint256 amount, uint256 alpha) private {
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
        try ILaunchFactoryTokenOps(_token).launchFactory() returns (address lf) {
            return lf;
        } catch {
            return address(0);
        }
    }

    function _excludeAccount(address account) private {
        uint256 nowTs = block.timestamp;
        uint64 curSlot = uint64(nowTs / _slotSeconds);
        _advanceGlobal(curSlot);
        UserState storage u = _users[account];
        _checkpointBeforeMutate(account, u);
        if (u.balance != 0) {
            _removeUserFromGlobal(account, u, curSlot);
            _eligibleSupply -= u.balance;
            u.balance = 0;
            u.cycleStart = 0;
        }
        _excluded[account] = true;
        emit ExcludedSet(account, true);
    }

    function _isTokenPool(address account) private view returns (bool) {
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
        address tok = _token;
        address t0;
        address t1;
        bool ok;
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, 0x0dfe168100000000000000000000000000000000000000000000000000000000)
            if staticcall(15000, account, m, 0x04, m, 0x20) {
                if eq(returndatasize(), 0x20) {
                    let u0 := mload(m)
                    if iszero(shr(160, u0)) {
                        t0 := u0
                        mstore(m, 0xd21220a700000000000000000000000000000000000000000000000000000000)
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
        if (msg.sender != _revenue && msg.sender != _launchFactory()) revert Unauthorized();
        if (excluded_ && _excluded[account]) return;
        if (
            account == address(0) || account == address(0xdead) || account == address(this) || account == _token
                || account == _revenue
        ) {
            revert InvalidWeightSnapshot();
        }
        if (_excluded[account] == excluded_) return;
        if (excluded_) {
            _excludeAccount(account);
        } else {
            uint256 nowTs = block.timestamp;
            uint256 p = _slotSeconds;
            uint64 curSlot = uint64(nowTs / p);
            uint256 alpha = nowTs - uint256(curSlot) * p;
            _advanceGlobal(curSlot);
            UserState storage u = _users[account];
            _checkpointBeforeMutate(account, u);
            _excluded[account] = false;
            uint256 bal = IERC20(_token).balanceOf(account);
            u.balance = uint128(bal);
            u.maturedBal = 0;
            u.headSlot = curSlot;
            u.ringMask = 0;
            if (bal != 0) {
                u.cycleStart = uint64(nowTs);
                if (u.firstSnap == 0) u.firstSnap = _snapshotCount + 1;
                _creditSlot(account, u, curSlot, bal, alpha);
                _eligibleSupply += bal;
            } else {
                u.cycleStart = 0;
            }
            emit ExcludedSet(account, false);
        }
    }

    function syncAccount(address account) external returns (bool) {
        if (_revenue == address(0) || _excluded[account] || !_isTokenPool(account)) return false;
        _excludeAccount(account);
        return true;
    }

    function isTokenPool(address account) external view returns (bool) {
        return _isTokenPool(account);
    }

    function _evalLiveUser(address account, UserState storage u, uint256 timestamp) private view returns (uint256 total) {
        uint256 p = _slotSeconds;
        uint256 curSlot = timestamp / p;
        uint256 alpha = timestamp - curSlot * p;
        unchecked {
            if (u.maturedBal != 0) {
                total = uint256(u.maturedBal) * (_MAX_MULTIPLIER_E6 * p * p);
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

    function currentWeight(address account) external view returns (uint256) {
        if (_revenue == address(0) || _excluded[account]) return 0;
        UserState storage u = _users[account];
        if (u.balance == 0) return 0;
        return _evalLiveUser(account, u, block.timestamp);
    }

    function bindLossMining(address mining_) external {
        if (!_canBindMining(msg.sender)) revert Unauthorized();
        if (mining_ != address(0) && _lossMining == address(0)) {
            _lossMining = mining_;
            if (!_excluded[mining_]) {
                _excludeAccount(mining_);
            }
        }
    }

    function _canBindMining(address caller) private view returns (bool) {
        if (caller == _revenue) return true;
        address lf = _launchFactory();
        if (lf != address(0)) {
            if (caller == lf) return true;
            try ILaunchFactoryPerpOps(lf).perpFactory() returns (address pf) {
                if (caller == pf) return true;
            } catch {}
        }
        try ICoinDaysRevenueRegOps(_revenue).registry() returns (address reg) {
            if (reg != address(0)) {
                try IProjectRegistryOwnerOps(reg).owner() returns (address own) {
                    if (caller == own) return true;
                } catch {}
            }
        } catch {}
        return false;
    }

    function totalWeight() public view returns (uint256 total) {
        if (_revenue == address(0)) return 0;
        uint256 nowTs = block.timestamp;
        uint256 p = _slotSeconds;
        uint256 curSlot = nowTs / p;
        uint256 alpha = nowTs - curSlot * p;
        unchecked {
            if (_globalMaturedBal != 0) {
                total = uint256(_globalMaturedBal) * (_MAX_MULTIPLIER_E6 * p * p);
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
        if (msg.sender != _revenue) revert InvalidWeightSnapshot();
        _advanceGlobal(uint64(block.timestamp / _slotSeconds));
        total = totalWeight();
        if (total == 0) revert InvalidWeightSnapshot();
        id = ++_snapshotCount;
        _snapshots[id] = Snapshot(uint64(block.timestamp), total);
        emit WeightSnapshot(id, uint64(block.timestamp), total);
    }

    function weightAt(address account, uint64 id) external view returns (uint256 total) {
        if (id == 0 || id > _snapshotCount) revert InvalidWeightSnapshot();
        uint256 snapTs = _snapshots[id].at;
        UserState storage u = _users[account];
        uint64 fromSnap = u.activeFromSnap == 0 ? 1 : u.activeFromSnap;
        if (id >= fromSnap) {
            if (_excluded[account] || u.balance == 0) return 0;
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
        uint256 p = _slotSeconds;
        uint256 curSlot = snapTs / p;
        uint256 alpha = snapTs - curSlot * p;
        unchecked {
            if (cp.maturedBal != 0) {
                total = uint256(cp.maturedBal) * (_MAX_MULTIPLIER_E6 * p * p);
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

    function onBalanceChange(address from, address to, uint256 amount) external returns (bytes4) {
        if (msg.sender != _token || _revenue == address(0)) revert InvalidWeightSnapshot();
        if (from == to || amount == 0) return ITokenObserver.onBalanceChange.selector;

        uint256 nowTs = block.timestamp;
        uint256 p = _slotSeconds;
        uint64 curSlot = uint64(nowTs / p);
        uint256 alpha = nowTs - uint256(curSlot) * p;
        _advanceGlobal(curSlot);

        if (!_excluded[from] && _isTokenPool(from)) {
            _excludeAccount(from);
        }
        if (!_excluded[from]) {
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
            if (subSupply != 0) _eligibleSupply -= subSupply;
            uf.balance = uint128(remBal);
            if (remBal != 0) {
                uf.cycleStart = uint64(nowTs);
                _creditSlot(from, uf, curSlot, remBal, alpha);
            } else {
                uf.cycleStart = 0;
            }

            if (_initialized && hasProject) {
                if (
                    from != address(this) && to != address(this) && !_isReentrant()
                        && _claimCursor[from] < _dayList[from].length
                ) {
                    _enterNonReentrant();
                    _slashSoldInternal(from, preSellNonFlash, true);
                    _exitNonReentrant();
                }
            } else {
                address mining = _lossMining;
                if (mining != address(0) && mining != address(this) && from != mining && to != mining) {
                    uint256 g0 = gasleft();
                    if (g0 <= 100_000) revert InvalidWeightSnapshot();
                    try ILossMiningOnSellOps(mining).onTokenSoldWithHeld(from, preSellNonFlash) {}
                    catch {
                        if (gasleft() * 32 < g0) revert InvalidWeightSnapshot();
                        uint256 g1 = gasleft();
                        try ILossMiningOnSellOps(mining).onTokenSold(from) {}
                        catch {
                            if (gasleft() * 32 < g1) revert InvalidWeightSnapshot();
                        }
                    }
                }
            }
        }

        if (!_excluded[to] && _isTokenPool(to)) {
            _excludeAccount(to);
        }
        if (!_excluded[to]) {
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
                if (ut.firstSnap == 0) ut.firstSnap = _snapshotCount + 1;
            }
            ut.balance = uint128(prevToBal + amount);
            _eligibleSupply += amount;
            _creditSlot(to, ut, curSlot, amount, alpha);
        }

        return ITokenObserver.onBalanceChange.selector;
    }

    // =========================================================================
    // Operator / Keeper / Warden Administration
    // =========================================================================

    function _selfBal() private view returns (uint256) {
        return _static1(_token, IERC20.balanceOf.selector, address(this), 50_000);
    }

    function _pullTokens(uint256 amount) private returns (uint256 added) {
        if (amount == 0) return 0;
        uint256 before = _selfBal();
        _safeTransferFrom(_token, msg.sender, address(this), amount);
        added = _selfBal() - before;
        if (_reserve + _owed + uint256(_queuedAmount) + added > type(uint128).max) revert BadParams();
    }

    function _onlyPhaseOpInit(uint32 days_, uint16 decayBps_) private view {
        if (msg.sender != _phaseOperator) revert NotPhaseOperator();
        _onlyInit();
        _checkPhaseSchedule(days_, decayBps_);
    }

    function _advanceSettleCursor(uint256 today_) private {
        uint256 cursor = settleCursor;
        uint256 scanEnd = _min(today_, cursor + 180);
        while (cursor < scanEnd) {
            if (_days[cursor].opened && _denominators[cursor] == 0) _settleEndedDay(cursor);
            unchecked {
                ++cursor;
            }
        }
        if (cursor != settleCursor) settleCursor = uint32(cursor);
    }

    function _launchPhaseNow(uint256 today_, uint256 added, uint32 days_, uint16 decayBps_) private {
        _advanceSettleCursor(today_);
        uint256 existingFree = _free(_reserve, _release.committed);
        if (existingFree != 0 && days_ < _minPhaseDays()) revert BadParams();
        uint256 totalAdded = added + _queuedAmount;
        if (existingFree + totalAdded == 0) revert BadParams();
        _clearQueued();
        _reserve += totalAdded;
        _phaseDays = days_;
        _startPhase(today_, days_, decayBps_, totalAdded);
        _topUpTodayBudget(today_);
    }

    function setPhaseOperator(address operator) external {
        if (msg.sender != _phaseOperator) revert NotPhaseOperator();
        if (operator == address(0)) revert ZeroAddress();
        _phaseOperator = operator;
        emit PhaseOperatorChanged(operator);
    }

    function addPhase(uint256 amount, uint32 days_, uint16 decayBps_) external nonReentrant {
        _onlyPhaseOpInit(days_, decayBps_);
        uint256 today_ = block.timestamp / DAY;
        if (today_ < _phaseEnd) revert PhaseRunning();
        _launchPhaseNow(today_, _pullTokens(amount), days_, decayBps_);
    }

    function prepareNextPhase(uint256 amount, uint32 days_, uint16 decayBps_) external nonReentrant {
        _onlyPhaseOpInit(days_, decayBps_);
        if (days_ < _minPhaseDays()) revert BadParams();
        uint256 today_ = block.timestamp / DAY;
        uint256 added = _pullTokens(amount);
        if (today_ >= _phaseEnd) {
            _launchPhaseNow(today_, added, days_, decayBps_);
            return;
        }
        uint256 nextQueued = uint256(_queuedAmount) + added;
        if (nextQueued == 0) revert BadParams();
        _queuedAmount = _u128(nextQueued);
        queuedDays = days_;
        queuedDecayBps = decayBps_;
        queuedConfigured = true;
        emit NextPhasePrepared(msg.sender, added, nextQueued, days_, decayBps_);
    }

    function _pullNonZeroPhased(uint256 amount) private returns (uint256 added) {
        added = _pullTokens(amount);
        if (added == 0) revert BadParams();
    }

    function _requirePhasedAmount(uint256 amount) private view {
        _onlyInit();
        if (!_phased || amount == 0) revert BadParams();
    }

    function contributeNextPhase(uint256 amount) external nonReentrant {
        _requirePhasedAmount(amount);
        if (!queuedConfigured && msg.sender != _phaseOperator) revert NotPhaseOperator();
        uint256 added = _pullNonZeroPhased(amount);
        uint256 today_ = block.timestamp / DAY;
        uint256 nextQueued = uint256(_queuedAmount) + added;
        _queuedAmount = _u128(nextQueued);
        if (today_ >= _phaseEnd) {
            _advanceSettleCursor(today_);
            _activateQueuedPhaseIfReady(today_);
            _topUpTodayBudget(today_);
            return;
        }
        emit NextPhaseContributed(msg.sender, added, nextQueued);
    }

    function sponsorCurrentPhase(uint256 amount) external nonReentrant {
        _requirePhasedAmount(amount);
        uint256 today_ = block.timestamp / DAY;
        _advanceSettleCursor(today_);
        if (today_ >= _phaseEnd) _activateQueuedPhaseIfReady(today_);
        if (today_ >= _phaseEnd) revert BadParams();
        uint256 added = _pullNonZeroPhased(amount);
        _reserve += added;
        emit CurrentPhaseSponsored(msg.sender, added, _boostActivePhaseDaily(today_, added));
    }

    function _onSold(address account, uint256 preSellNonFlash, bool hasHeld) private {
        if (msg.sender != coinDaysWeights && msg.sender != _warden) revert NotWarden();
        _slashSoldInternal(account, preSellNonFlash, hasHeld);
    }

    function onTokenSold(address account) external nonReentrant {
        _onSold(account, 0, false);
    }

    function onTokenSoldWithHeld(address account, uint256 preSellNonFlash) external nonReentrant {
        _onSold(account, preSellNonFlash, true);
    }

    function _onlyWarden() private view {
        if (msg.sender != _warden) revert NotWarden();
    }

    function _dayShare(Day memory day, uint256 counted, uint256 denom) private pure returns (uint256) {
        return day.loss == 0 ? 0 : _min((uint256(day.budget) * counted) / denom, day.budget);
    }

    function voidDay(address account, uint256 d) external nonReentrant {
        _onlyWarden();
        AccountDay memory a = _accountDays[account][d];
        if (a.voided || a.loss == 0) revert NothingToClaim();
        uint256 returned;
        uint256 counted = _counted(a);
        unchecked {
            if (a.claimed) {
                Vest memory v = _vests[account][d];
                returned = v.reward - v.paid;
                _owed -= returned;
                _reserve += returned;
            } else if (_denominators[d] != 0) {
                uint256 share = _dayShare(_days[d], counted, _denominators[d]);
                uint256 cap = _restoreCaps[account][d];
                if (cap != 0) {
                    if (share > cap - 1) share = cap - 1;
                    delete _restoreCaps[account][d];
                }
                _release.committed -= uint128(_min(_release.committed, share));
            }
            _days[d].loss -= uint120(_min(uint256(_days[d].loss), counted));
        }
        _accountDays[account][d].voided = true;
        emit RewardVoided(account, d, returned);
    }

    function restoreDay(address account, uint256 d) external nonReentrant {
        _onlyWarden();
        AccountDay memory a = _accountDays[account][d];
        if (!a.voided) revert NothingToClaim();
        a.voided = false;
        _accountDays[account][d].voided = false;
        uint256 restored;
        uint256 counted = _counted(a);
        _days[d].loss += uint120(counted);
        if (a.claimed) {
            Vest memory v = _vests[account][d];
            unchecked {
                restored = _min(v.reward - v.paid, _free(_reserve, _release.committed));
                _reserve -= restored;
                _owed += restored;
                _vests[account][d].reward = uint128(v.paid + restored);
            }
        } else if (_denominators[d] != 0) {
            // Allow multisig to restore a falsely voided account even if it was voided pre-settle.
            // Recompute the denominator with the restored loss included (`effDenom >= storedDenom`) so the restored
            // account only receives its fair diluted share (never 2x DAILY) funded strictly from free reserve.
            Day memory day = _days[d];
            unchecked {
                uint256 storedDenom = _denominators[d];
                uint256 effDenom = _max(storedDenom, _denominator(d, day.loss));
                uint256 share = _dayShare(day, counted, effDenom);
                uint256 rawShare = _dayShare(day, counted, storedDenom);
                restored = _min(share, _free(_reserve, _release.committed));
                _release.committed += uint128(restored);
                if (restored < rawShare) _restoreCaps[account][d] = uint128(restored) + 1;
                else delete _restoreCaps[account][d];
            }
        }
        uint256 cursor = _claimCursor[account];
        if (cursor != 0) {
            uint256[] storage list = _dayList[account];
            uint256 len = list.length;
            uint256 lo;
            uint256 hi = _min(cursor, len);
            unchecked {
                while (lo < hi) {
                    uint256 mid = (lo + hi) >> 1;
                    if (list[mid] < d) lo = mid + 1;
                    else hi = mid;
                }
            }
            if (lo < cursor && lo < len && list[lo] == d) _claimCursor[account] = lo;
        }
        emit RewardRestored(account, d, restored);
    }
}
