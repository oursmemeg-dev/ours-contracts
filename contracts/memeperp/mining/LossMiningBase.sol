// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {MiningParams, MiningLimits} from "../interfaces/ILossMining.sol";
import {IMarketRegistry} from "../interfaces/IMarketRegistry.sol";
import {MemeTwapOracle} from "../oracle/MemeTwapOracle.sol";

interface IUsdPriceSource {
    function price(address asset) external view returns (uint256 usd18, uint64 updatedAt);
}

interface IProjectRegistryMining {
    function dividendOf(address project) external view returns (address);
    function executionPaused(address project) external view returns (bool);
}

interface ICoinDaysDividendMining {
    function weightsOf(address project) external view returns (address);
    function fundReward(address project, address asset, uint256 amount) external;
}

interface ICoinDaysWeightsMining {
    function nonFlashBalance(address account) external view returns (uint256);
}

/// @dev Unified storage layout, immutables, and shared internal math for `LossMining` and `LossMiningOps`.
/// Uses `internal` visibility on state/immutables so `LossMiningOps` emits zero redundant getter dispatchers,
/// keeping both runtime and EIP-3860 initcode sizes comfortably below protocol limits.
abstract contract LossMiningBase {
    uint256 internal constant _REENTRANCY_SLOT = 0x9b779b17422d0df92223018b32b4d1fa46e071723d6817e2486d003becc55f00;
    error Reentrant();
    error TransferFailed();
    error InvalidWeightSnapshot();
    error Unauthorized();

    modifier nonReentrant() {
        _enterNonReentrant();
        _;
        _exitNonReentrant();
    }

    function _isReentrant() internal view returns (bool locked) {
        assembly ("memory-safe") {
            locked := tload(_REENTRANCY_SLOT)
        }
    }

    function _enterNonReentrant() internal {
        assembly ("memory-safe") {
            if tload(_REENTRANCY_SLOT) {
                mstore(0x00, 0xab143c06) // Reentrant()
                revert(0x1c, 0x04)
            }
            tstore(_REENTRANCY_SLOT, 1)
        }
    }

    function _exitNonReentrant() internal {
        assembly ("memory-safe") {
            tstore(_REENTRANCY_SLOT, 0)
        }
    }

    function _u128(uint256 v) internal pure returns (uint128) {
        if (v > type(uint128).max) revert BadParams();
        return uint128(v);
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _max(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a : b;
    }

    function _mulDiv(uint256 x, uint256 y, uint256 d) internal pure returns (uint256 z) {
        assembly ("memory-safe") {
            let mm := mulmod(x, y, not(0))
            let p0 := mul(x, y)
            let p1 := sub(sub(mm, p0), lt(mm, p0))
            if iszero(gt(d, p1)) { revert(0, 0) }
            if iszero(p1) {
                z := div(p0, d)
            }
            if p1 {
                let rem := mulmod(x, y, d)
                p1 := sub(p1, gt(rem, p0))
                p0 := sub(p0, rem)
                let twos := and(d, sub(0, d))
                d := div(d, twos)
                p0 := div(p0, twos)
                p0 := or(p0, mul(p1, add(div(sub(0, twos), twos), 1)))
                let inv := xor(mul(3, d), 2)
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                z := mul(p0, inv)
            }
        }
    }

    function _call2(address target, bytes4 sel, address a, uint256 b) internal returns (bool ok) {
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, sel)
            mstore(add(m, 0x04), and(a, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(m, 0x24), b)
            mstore(0x00, 0)
            let s := call(gas(), target, 0, m, 0x44, 0x00, 0x20)
            ok := and(s, or(iszero(returndatasize()), and(gt(returndatasize(), 31), eq(mload(0x00), 1))))
        }
    }

    function _call3(address target, bytes4 sel, address a, address b, uint256 c) internal returns (bool ok) {
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, sel)
            mstore(add(m, 0x04), and(a, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(m, 0x24), and(b, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(m, 0x44), c)
            mstore(0x00, 0)
            let s := call(gas(), target, 0, m, 0x64, 0x00, 0x20)
            ok := and(s, or(iszero(returndatasize()), and(gt(returndatasize(), 31), eq(mload(0x00), 1))))
        }
    }

    function _safeTransfer(address tok, address to, uint256 amount) internal {
        if (tok.code.length == 0 || !_call2(tok, IERC20.transfer.selector, to, amount)) {
            revert TransferFailed();
        }
    }

    function _safeTransferFrom(address tok, address from, address to, uint256 amount) internal {
        if (tok.code.length == 0 || !_call3(tok, IERC20.transferFrom.selector, from, to, amount)) {
            revert TransferFailed();
        }
    }

    function _forceApprove(address tok, address spender, uint256 amount) internal {
        if (!_call2(tok, IERC20.approve.selector, spender, amount)) {
            if (
                !_call2(tok, IERC20.approve.selector, spender, 0)
                    || !_call2(tok, IERC20.approve.selector, spender, amount)
            ) revert TransferFailed();
        }
    }

    function _static0(address target, bytes4 sel, uint256 gasLim) internal view returns (uint256 out) {
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, sel)
            if staticcall(gasLim, target, m, 0x04, 0x00, 0x20) {
                if gt(returndatasize(), 31) { out := mload(0x00) }
            }
        }
    }

    function _static1(address target, bytes4 sel, address a, uint256 gasLim) internal view returns (uint256 out) {
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, sel)
            mstore(add(m, 0x04), and(a, 0xffffffffffffffffffffffffffffffffffffffff))
            if staticcall(gasLim, target, m, 0x24, 0x00, 0x20) {
                if gt(returndatasize(), 31) { out := mload(0x00) }
            }
        }
    }

    function _readTwap(bytes4 selector, uint256 window) private view returns (uint256 price, bool noHistory) {
        address target = _oracle;
        address project = _token;
        bytes4 missing = MemeTwapOracle.NoHistory.selector;
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, selector)
            mstore(add(m, 0x04), and(project, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(m, 0x24), window)
            let ok := staticcall(80000, target, m, 0x44, 0x00, 0x20)
            if and(ok, eq(returndatasize(), 32)) { price := mload(0x00) }
            if and(iszero(ok), eq(returndatasize(), 4)) {
                noHistory := eq(shr(224, mload(0x00)), shr(224, missing))
            }
        }
    }

    // ---- 7-day 1.2x coin-day constants ----
    uint256 internal constant _DEFAULT_MAX_DURATION = 7 days;
    uint256 internal constant _CAP_DAYS = 7;
    uint256 internal constant _SLOTS_PER_DAY = 8;
    uint256 internal constant _NUM_SLOTS = 56;
    uint256 internal constant _BASE_MULTIPLIER_E6 = 1_000_000;
    uint256 internal constant _MAX_MULTIPLIER_E6 = 12_915_904;
    uint256 internal constant _D0_SLOT_E6 = 125_000;

    // ---- LossMining constants ----
    uint256 internal constant DAY = 1 days;
    uint256 internal constant _FULL_HOLD = 1 days;
    uint256 internal constant YEAR = 365 days;
    uint256 internal constant MAX_CLAIM = 30;
    uint256 internal constant AVG_DAYS = 7;
    uint256 internal constant MAX_PHASE_DAYS = 3650;
    uint256 internal constant MIN_ROLLOVER_DAYS = 7;
    uint256 internal constant MONTH_DAYS = 30;
    uint256 internal constant _MAX_DECAY_BPS = 9900;
    uint256 internal constant MAX_VEST_DAYS = 25;
    uint256 internal constant MAX_USER_VEST_DAYS = 15;

    // ---- Shared immutables ----
    uint64 internal immutable _maxDuration;
    uint64 internal immutable _slotSeconds;
    IMarketRegistry internal immutable _registry;
    address internal immutable _oracle;
    address internal immutable _factory;
    uint256 internal immutable _yearRateBps;
    uint256 internal immutable _minHoldSeconds;
    uint256 internal immutable _rewardCapBps;
    uint256 internal immutable _feeCapBps;
    uint256 internal immutable _accountDayCapUsdc;
    uint256 internal immutable _vestDays;
    uint256 internal immutable _minDayLossUsdc;
    address internal immutable _warden;

    // ---- Coin-day observer storage ----
    struct Bucket {
        uint128 amt;
        uint128 offsetVal;
    }

    struct UserState {
        uint128 balance;
        uint128 maturedBal;
        uint64 headSlot;
        uint64 ringMask;
        uint64 cycleStart;
        uint64 firstSnap;
        uint64 activeFromSnap;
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

    address internal _token;
    address internal _revenue;
    address internal _lossMining;

    mapping(address => bool) internal _excluded;
    mapping(address => InboundGuard) internal _inboundGuard;
    mapping(address => UserState) internal _users;
    mapping(address => mapping(uint256 => Bucket)) internal _userBuckets;
    mapping(address => FrozenCheckpoint[]) internal _history;
    mapping(address => FrozenBucket[]) internal _frozenBuckets;

    mapping(uint64 => Snapshot) internal _snapshots;
    uint64 internal _snapshotCount;
    uint256 internal _eligibleSupply;

    uint128 internal _globalMaturedBal;
    uint64 internal _globalHeadSlot;
    uint64 internal _globalRingMask;

    // ---- LossMining storage ----
    address internal _market;
    address internal quoteAsset;
    bool internal _pricingSet;
    IUsdPriceSource internal quoteUsdSource;
    uint64 internal quoteMaxAge;
    uint8 internal quoteDecimals;

    struct Day {
        uint120 loss;
        uint128 budget;
        bool opened;
    }

    struct AccountDay {
        uint80 loss;
        uint80 fees;
        uint80 heldScaled;
        bool claimed;
        bool voided;
    }

    struct Vest {
        uint128 reward;
        uint128 paid;
    }

    struct Release {
        uint128 daily;
        uint128 committed;
    }

    struct VestCheckpoint {
        uint128 banked;
        uint64 fromTs;
    }

    struct Totals {
        uint256 price;
        uint256 reserve;
        uint256 committed;
    }

    bool internal _initialized;
    uint64 internal _startTime;
    uint16 internal currentYear;
    bool internal hasProject;
    uint8 internal heldShift;
    bool internal _phased;
    uint32 internal _phaseEnd;
    uint32 internal _phaseCount;
    uint32 internal _monthEnd;
    uint16 internal _decayBps;
    uint32 internal _phaseDays;
    uint256 internal _reserve;
    uint256 internal _yearStartReserve;
    Release internal _release;

    mapping(uint256 => Day) internal _days;
    mapping(address => mapping(uint256 => AccountDay)) internal _accountDays;
    mapping(address => uint256[]) internal _dayList;
    mapping(address => uint256) internal _claimCursor;
    mapping(uint256 => uint256) internal _denominators;
    mapping(address => mapping(uint256 => Vest)) internal _vests;
    uint256 internal _owed;
    mapping(address => mapping(uint256 => bool)) internal _voidedBeforeSettle;
    mapping(address => mapping(uint256 => uint128)) internal _restoreCaps;
    uint32 internal settleCursor;
    uint128 internal _queuedAmount;
    uint32 internal queuedDays;
    uint16 internal queuedDecayBps;
    bool internal queuedConfigured;

    address internal projectRegistry;
    address internal coinDaysWeights;
    bool internal dividendLinked;
    bool internal _observerInitialized;
    mapping(address => mapping(uint256 => VestCheckpoint)) internal _vestCheckpoints;
    mapping(address => mapping(uint256 => uint8)) internal _preSettleSlashes;
    address internal _phaseOperator;
    uint8 internal _poolVestDays;
    bool internal _poolVestDaysSet;
    Bucket[64] internal _globalBuckets;

    event WeightSnapshot(uint64 indexed id, uint64 at, uint256 totalWeight);
    event ExcludedSet(address indexed account, bool excluded);
    event RewardVoided(address indexed account, uint256 indexed day, uint256 returned);
    event RewardRestored(address indexed account, uint256 indexed day, uint256 restored);
    event NextPhasePrepared(address indexed operator, uint256 added, uint256 totalQueued, uint32 days_, uint16 decayBps);
    event NextPhaseContributed(address indexed contributor, uint256 added, uint256 totalQueued);
    event CurrentPhaseSponsored(address indexed sponsor, uint256 added, uint256 newDaily);
    event UnvestedSlashedOnSell(address indexed account, uint256 totalSlashed, uint256 returnedToPool, uint256 fundedToDividend);
    event PhaseStarted(uint256 indexed phase, uint256 added, uint256 days_, uint256 decayBps, uint256 endDay, uint256 daily);
    event PhaseOperatorChanged(address operator);

    error NotCallback();
    error NotFactory();
    error AlreadyInitialized();
    error NotInitialized();
    error BadParams();
    error ZeroAddress();
    error NotPhaseOperator();
    error PhaseRunning();
    error NotWarden();
    error NothingToClaim();
    error NoPrice();
    error PricingAlreadySet();

    constructor(
        IMarketRegistry registry_,
        address oracle_,
        MiningParams memory p,
        address factory_,
        MiningLimits memory l,
        uint64 bonusDuration_
    ) {
        if (bonusDuration_ < 1 hours || bonusDuration_ > 365 days) revert InvalidWeightSnapshot();
        if (address(registry_) == address(0) || oracle_ == address(0) || factory_ == address(0)) revert ZeroAddress();
        if (p.yearRateBps > 10000 || p.rewardCapBps > 10000 || p.feeCapBps > 100000) revert BadParams();
        if (l.vestDays > MAX_VEST_DAYS) revert BadParams();
        _maxDuration = bonusDuration_;
        _slotSeconds = uint64(bonusDuration_ / _NUM_SLOTS);
        _accountDayCapUsdc = l.accountDayCapUsdc;
        _vestDays = l.vestDays;
        _minDayLossUsdc = l.minDayLossUsdc;
        _warden = l.warden;
        _registry = registry_;
        _oracle = oracle_;
        _factory = factory_;
        _yearRateBps = p.yearRateBps;
        _minHoldSeconds = p.minHoldSeconds;
        _rewardCapBps = p.rewardCapBps;
        _feeCapBps = p.feeCapBps;
        _market = address(1);
    }

    function _nonFlashBalanceInternal(address account) internal view returns (uint256) {
        if (_excluded[account]) return 0;
        uint256 bal = _users[account].balance;
        if (bal == 0) return 0;
        InboundGuard memory g = _inboundGuard[account];
        if (g.at == block.timestamp) {
            return bal > g.amount ? bal - g.amount : 0;
        }
        return bal;
    }

    function _onlyInit() internal view {
        if (!_initialized) revert NotInitialized();
    }

    function _free(uint256 res, uint256 com) internal pure returns (uint256) {
        unchecked {
            return res > com ? res - com : 0;
        }
    }

    function _minPhaseDays() internal view returns (uint256) {
        return _min(uint256(_phaseDays == 0 ? MIN_ROLLOVER_DAYS : _phaseDays), MIN_ROLLOVER_DAYS);
    }

    function _clearQueued() internal {
        _queuedAmount = 0;
        queuedDays = 0;
        queuedDecayBps = 0;
        queuedConfigured = false;
    }

    function _checkPhaseSchedule(uint32 days_, uint16 decayBps_) internal pure {
        if (days_ == 0 || days_ > MAX_PHASE_DAYS || decayBps_ > _MAX_DECAY_BPS) revert BadParams();
    }

    function _decayedDaily(uint256 daily, uint256 d) internal view returns (uint256 out, uint256 me) {
        out = daily;
        me = _monthEnd;
        unchecked {
            uint256 q = 10000 - _decayBps;
            while (d >= me) {
                out = (out * q) / 10000;
                me += MONTH_DAYS;
            }
        }
    }

    function _calcRemainingDaily(uint256 pool, uint256 today_, uint256 endDay, uint256 curMonthEnd, uint256 decay)
        internal
        pure
        returns (uint256)
    {
        if (pool == 0 || today_ >= endDay) return 0;
        unchecked {
            uint256 me = curMonthEnd;
            while (today_ >= me) me += MONTH_DAYS;
            uint256 weight;
            uint256 w = 1e36;
            uint256 cursor = today_;
            uint256 q = 10000 - decay;
            while (cursor < endDay) {
                uint256 segEnd = _min(endDay, me);
                weight += w * (segEnd - cursor);
                cursor = segEnd;
                me += MONTH_DAYS;
                w = (w * q) / 10000;
            }
            return (pool * 1e36) / weight;
        }
    }

    function _calcPhaseDaily(uint256 free, uint256 days_, uint256 decay) internal pure returns (uint256) {
        return _calcRemainingDaily(free, 0, days_, MONTH_DAYS, decay);
    }

    function _startPhase(uint256 today_, uint256 days_, uint256 decay, uint256 added) internal {
        uint256 free = _free(_reserve, _release.committed);
        uint256 daily = _calcPhaseDaily(free, days_, decay);
        _release.daily = _u128(daily);
        _phaseEnd = uint32(today_ + days_);
        _monthEnd = uint32(today_ + MONTH_DAYS);
        _decayBps = uint16(decay);
        emit PhaseStarted(++_phaseCount, added, days_, decay, today_ + days_, daily);
    }

    function _phaseDaily(uint256 d, Release memory rel) internal returns (uint256) {
        if (d >= _monthEnd) {
            (uint256 daily, uint256 me) = _decayedDaily(rel.daily, d);
            rel.daily = uint128(daily);
            _monthEnd = uint32(me);
        }
        return rel.daily;
    }

    function _topUpTodayBudget(uint256 today_) internal {
        if (today_ != block.timestamp / DAY || _denominators[today_] != 0) return;
        Day memory day = _days[today_];
        if (!day.opened) return;
        Release memory rel = _release;
        bool phased = _phased;
        bool monthRolled = phased && today_ >= _monthEnd;
        uint256 target = phased ? _phaseDaily(today_, rel) : rel.daily;
        if (day.budget >= target) {
            _release = rel;
            return;
        }
        uint256 add = _min(target - day.budget, _free(_reserve, rel.committed));
        if (add != 0) {
            day.budget += uint128(add);
            rel.committed += uint128(add);
            _days[today_] = day;
            _release = rel;
            _emitDayOpened(today_, day.budget);
        } else if (monthRolled) {
            _release.daily = rel.daily;
        }
    }

    function _boostActivePhaseDaily(uint256 today_, uint256 addedAmount) internal returns (uint256 newDaily) {
        (uint256 curDaily, uint256 me) = _decayedDaily(_release.daily, today_);
        _monthEnd = uint32(me);
        uint256 effEnd = _max(uint256(_phaseEnd), today_ + MIN_ROLLOVER_DAYS);
        uint256 deltaDaily = _calcRemainingDaily(addedAmount, today_, effEnd, me, _decayBps);
        newDaily = curDaily + deltaDaily;
        _release.daily = _u128(newDaily);
        if (_days[today_].opened && _denominators[today_] == 0) _topUpTodayBudget(today_);
    }

    function _resolvedQueuedSchedule() internal view returns (uint32 days_, uint16 decay) {
        if (queuedConfigured) {
            days_ = queuedDays;
            decay = queuedDecayBps;
        } else {
            days_ = _phaseDays == 0 ? 30 : _phaseDays;
            decay = _decayBps;
        }
        if (_free(_reserve, _release.committed) != 0) {
            uint256 minDays = _minPhaseDays();
            if (days_ < minDays) days_ = uint32(minDays);
        }
    }

    function _activateQueuedPhaseIfReady(uint256 d) internal returns (bool activated) {
        if (!_phased || d < _phaseEnd || _queuedAmount == 0) return false;
        uint256 added = _queuedAmount;
        (uint32 days_, uint16 decay) = _resolvedQueuedSchedule();
        _clearQueued();
        _reserve += added;
        _phaseDays = days_;
        _startPhase(d, days_, decay, added);
        return true;
    }

    function _previewYear() internal view returns (bool) {
        return _initialized && !_phased && (block.timestamp - _startTime) / YEAR > currentYear;
    }

    function _rollYear() internal {
        if (!_initialized || _phased) return;
        uint256 y = (block.timestamp - _startTime) / YEAR;
        uint16 cy = currentYear;
        if (cy >= y) return;
        uint256 base = _free(_reserve, _release.committed);
        _yearStartReserve = base;
        uint128 daily = _u128((base * _yearRateBps) / 10000 / 365);
        _release.daily = daily;
        while (cy < y) {
            unchecked {
                ++cy;
            }
            _emitYearRolled(cy, base, daily);
        }
        currentYear = cy;
    }

    function _counted(AccountDay memory a) internal view returns (uint256 c) {
        if (a.voided) return 0;
        c = a.loss;
        if (_accountDayCapUsdc != 0 && c > _accountDayCapUsdc) c = _accountDayCapUsdc;
    }

    function _avgLoss(uint256 d) internal view returns (uint256) {
        uint256 first = _startTime / DAY;
        uint256 n = d > first ? _min(d - first, AVG_DAYS) : 0;
        if (n <= 1) return 0;
        unchecked {
            uint256 sum;
            uint256 maxDay;
            for (uint256 i = 1; i <= n; ++i) {
                uint256 l = _days[d - i].loss;
                sum += l;
                if (l > maxDay) maxDay = l;
            }
            return (sum - maxDay) / (n - 1);
        }
    }

    function _denominator(uint256 d, uint256 dayLoss) internal view returns (uint256) {
        return _max(_max(_max(dayLoss, _avgLoss(d)), _minDayLossUsdc), 1);
    }

    function _tryPrice() internal view returns (uint256 price) {
        if (_rewardCapBps == 0 && _feeCapBps == 0) return 1;
        // Require a fully covered 30m TWAP so newly graduated pools cannot settle against sub-minute spot prices.
        (price,) = _readTwap(MemeTwapOracle.twapE36Covered.selector, 1800);
        if (price == 0) return 0;
        (uint256 day, bool noHistory) = _readTwap(MemeTwapOracle.twapE36Covered.selector, 1 days);
        // Only a genuinely young pool (>=30m, <24h) may use the covered 30m price alone. Retry settlement on oracle errors.
        if (day == 0 && !noHistory) return 0;
        if (day > price) price = day;
    }

    function _price() internal view returns (uint256 price) {
        price = _tryPrice();
        if (price == 0) revert NoPrice();
    }

    function _tryMemeUsdX36(uint256 priceE36) internal view returns (uint256) {
        address src = address(quoteUsdSource);
        address qa = quoteAsset;
        bytes4 sel = IUsdPriceSource.price.selector;
        uint256 quoteUsd18;
        uint256 at;
        bool ok;
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, sel)
            mstore(add(m, 0x04), and(qa, 0xffffffffffffffffffffffffffffffffffffffff))
            if staticcall(gas(), src, m, 0x24, m, 0x40) {
                if gt(returndatasize(), 63) {
                    quoteUsd18 := mload(m)
                    at := and(mload(add(m, 0x20)), 0xffffffffffffffff)
                    ok := 1
                }
            }
        }
        if (!ok || quoteUsd18 == 0 || at == 0 || block.timestamp > at + quoteMaxAge) return 0;
        return _mulDiv(priceE36, quoteUsd18, 10 ** quoteDecimals);
    }

    function _tryReward(AccountDay memory a, Day memory day, uint256 denominator, uint256 priceE36)
        internal
        view
        returns (bool ok, uint256 share, uint256 r)
    {
        uint256 counted = _counted(a);
        if (counted == 0 || a.claimed || day.loss == 0) return (true, 0, 0);
        share = _min((uint256(day.budget) * counted) / denominator, day.budget);
        r = share;
        if (_rewardCapBps == 0 && _feeCapBps == 0) return (true, share, r);
        if (!_pricingSet) {
            uint256 dec = 6;
            address u = _registry.usdc();
            if (u != address(0)) {
                uint256 d = _static0(u, IERC20Metadata.decimals.selector, 25_000);
                if (d != 0 && d <= 18) dec = d;
            }
            uint256 scale = 10 ** (26 + dec);
            if (_rewardCapBps != 0) r = _min(r, _mulDiv(counted * _rewardCapBps, scale, priceE36));
            if (_feeCapBps != 0) r = _min(r, _mulDiv(uint256(a.fees) * _feeCapBps, scale, priceE36));
            return (true, share, r);
        }
        uint256 usdX36 = _tryMemeUsdX36(priceE36);
        if (usdX36 == 0) return (false, 0, 0);
        if (_rewardCapBps != 0) {
            r = _min(r, _mulDiv((counted * 1e12 * _rewardCapBps) / 10_000, 1e36, usdX36));
        }
        if (_feeCapBps != 0) {
            r = _min(r, _mulDiv((uint256(a.fees) * 1e12 * _feeCapBps) / 10_000, 1e36, usdX36));
        }
        return (true, share, r);
    }

    function _nonFlashHeld(address account) internal view returns (uint256) {
        if (_observerInitialized) {
            return _nonFlashBalanceInternal(account);
        }
        address w = coinDaysWeights;
        if (w == address(0)) return 0;
        if (w == address(this)) return _nonFlashBalanceInternal(account);
        return _static1(w, ICoinDaysWeightsMining.nonFlashBalance.selector, account, 35_000);
    }

    /// @dev The holding cap applies only when the pool can see non-flash holdings (its own observer
    /// or a CoinDaysWeights). An imported token has neither, so every holding would read 0 and halve every reward.
    function _holdingTracked() internal view returns (bool) {
        return hasProject && (_observerInitialized || coinDaysWeights != address(0));
    }

    function _applyHoldingAndPreSlash(
        address account,
        AccountDay memory a,
        uint256 d,
        uint256 rawR,
        uint256 heldOverride,
        bool hasHeldOverride
    ) internal view returns (uint256 afterHold, uint256 finalR) {
        afterHold = rawR;
        uint8 ps = _preSettleSlashes[account][d];
        uint64 sellTs = _vestCheckpoints[account][d].fromTs;
        if (_holdingTracked() && afterHold != 0) {
            unchecked {
                uint256 snapHeld = a.heldScaled == 0
                    ? 0
                    : ((uint256(a.heldScaled) << heldShift) | ((uint256(1) << heldShift) - 1));
                uint256 liveHeld = hasHeldOverride ? heldOverride : _nonFlashHeld(account);
                uint256 heldCap = (ps == 3 || (ps == 1 && sellTs != 0)) ? snapHeld : _min(snapHeld, liveHeld);
                if (afterHold > heldCap) {
                    afterHold = heldCap + (afterHold - heldCap) / 2;
                }
            }
        }
        if (ps == 1 && _effectiveVestDays() > 0) {
            uint256 banked = sellTs == 0 ? 0 : _vestedAt(afterHold, d, sellTs);
            finalR = afterHold - (afterHold - banked) / 2;
        } else {
            finalR = afterHold;
        }
    }

    function _finalizeDayBucket(uint256 d, Day memory day, uint256 committedIn)
        internal
        returns (uint256 denominator, uint256 uncommit)
    {
        denominator = _denominator(d, day.loss);
        _denominators[d] = denominator;
        unchecked {
            uncommit = _min(committedIn, day.budget - (uint256(day.budget) * day.loss) / denominator);
        }
        _emitDaySettled(d, day.loss, denominator, uncommit);
    }

    function _settleEndedDay(uint256 d) internal returns (uint256 uncommit) {
        if (d >= block.timestamp / DAY) return 0;
        Day memory day = _days[d];
        if (!day.opened || _denominators[d] != 0) return 0;
        (, uncommit) = _finalizeDayBucket(d, day, _release.committed);
        if (uncommit != 0) {
            unchecked {
                _release.committed -= uint128(uncommit);
            }
        }
    }

    function _sendToDividend(uint256 amount) internal returns (uint256 sent) {
        if (amount == 0 || !dividendLinked || projectRegistry == address(0)) return 0;
        address proj = _token;
        if (_static1(projectRegistry, IProjectRegistryMining.executionPaused.selector, proj, 25_000) != 0) {
            return 0;
        }
        address divAddr = address(
            uint160(_static1(projectRegistry, IProjectRegistryMining.dividendOf.selector, proj, 25_000))
        );
        if (divAddr == address(0)) return 0;
        _forceApprove(_token, divAddr, amount);
        if (_call3(divAddr, ICoinDaysDividendMining.fundReward.selector, proj, proj, amount)) sent = amount;
        else _forceApprove(_token, divAddr, 0);
    }

    function _settleCore(
        address account,
        AccountDay memory a,
        uint256 d,
        Totals memory t,
        uint256 heldOverride,
        bool hasHeldOverride
    ) internal returns (uint256 r) {
        Day memory day = _days[d];
        uint256 denominator = _denominators[d];
        if (denominator == 0) {
            uint256 uncommit;
            (denominator, uncommit) = _finalizeDayBucket(d, day, t.committed);
            unchecked {
                t.committed -= uncommit;
            }
        }
        if (t.price == 0) t.price = _price();
        (bool ok, uint256 share, uint256 r0) = _tryReward(a, day, denominator, t.price);
        if (!ok) revert NoPrice();
        uint256 cap = _restoreCaps[account][d];
        if (cap != 0) {
            unchecked {
                uint256 maxShare = cap - 1;
                if (share > maxShare) share = maxShare;
                if (r0 > maxShare) r0 = maxShare;
            }
            delete _restoreCaps[account][d];
        }
        (uint256 afterHold, uint256 rAfter) =
            _applyHoldingAndPreSlash(account, a, d, r0, heldOverride, hasHeldOverride);
        unchecked {
            r = _min(rAfter, t.reserve);
            t.reserve -= r;
            t.committed -= _min(t.committed, share);
            uint256 preSlashed = afterHold > rAfter ? afterHold - rAfter : 0;
            if (_preSettleSlashes[account][d] == 1) {
                _preSettleSlashes[account][d] = 2;
                uint64 sellTs = _vestCheckpoints[account][d].fromTs;
                if (sellTs != 0) {
                    uint256 banked = _vestedAt(afterHold, d, sellTs);
                    _vestCheckpoints[account][d] = VestCheckpoint(uint128(banked), sellTs);
                }
                if (preSlashed != 0) {
                    uint256 actualPreSlashed = _min(preSlashed, _free(t.reserve, t.committed));
                    uint256 sentDiv = _sendToDividend(actualPreSlashed / 2);
                    if (sentDiv != 0) t.reserve -= sentDiv;
                }
            }
        }
    }

    function _effectiveVestDays() internal view returns (uint256) {
        return _poolVestDaysSet ? uint256(_poolVestDays) : _vestDays;
    }

    function _vestedAt(uint256 reward, uint256 d, uint256 ts) internal view returns (uint256) {
        uint256 vd = _effectiveVestDays();
        if (vd == 0) return reward;
        unchecked {
            uint256 start = (d + 1) * DAY;
            if (ts <= start) return 0;
            uint256 elapsed = ts - start;
            uint256 span = vd * DAY;
            return elapsed >= span ? reward : (reward * elapsed) / span;
        }
    }

    function _vested(uint256 reward, uint256 d) internal view returns (uint256) {
        return _vestedAt(reward, d, block.timestamp);
    }

    function _vestedOf(address account, uint256 d, uint256 reward) internal view returns (uint256) {
        uint256 vd = _effectiveVestDays();
        if (vd == 0) return reward;
        VestCheckpoint memory cp = _vestCheckpoints[account][d];
        if (cp.fromTs == 0) return _vested(reward, d);
        unchecked {
            uint256 banked;
            if (_preSettleSlashes[account][d] == 1) {
                uint256 start = (d + 1) * DAY;
                uint256 span = vd * DAY;
                uint256 el = cp.fromTs > start ? uint256(cp.fromTs) - start : 0;
                banked = el >= span ? reward : (2 * reward * el) / (span + el);
            } else {
                banked = _min(uint256(cp.banked), reward);
            }
            uint256 endTs = (d + 1 + vd) * DAY;
            if (block.timestamp <= cp.fromTs) return banked;
            if (block.timestamp >= endTs) return reward;
            return banked + ((reward - banked) * (block.timestamp - uint256(cp.fromTs))) / (endTs - uint256(cp.fromTs));
        }
    }

    function _slashSoldInternal(address account, uint256 heldOverride, bool hasHeldOverride) internal {
        if (!_initialized || account == address(0)) return;
        uint256[] storage list = _dayList[account];
        uint256 cur = _claimCursor[account];
        uint256 i = list.length;
        uint256 today_ = block.timestamp / DAY;
        uint256 vd = _effectiveVestDays();
        Totals memory t = Totals(0, _reserve, _release.committed);
        uint256 totalSlashed;
        uint256 steps;
        uint256 scanned;

        while (i > cur && steps < MAX_CLAIM && scanned < MAX_CLAIM * 2) {
            uint256 d;
            bool matured;
            unchecked {
                --i;
                ++scanned;
                d = list[i];
                matured = d < today_ && (vd == 0 || (d + 1 + vd) * DAY <= block.timestamp);
            }
            if (_preSettleSlashes[account][d] != 0 || (matured && _accountDays[account][d].claimed)) continue;
            unchecked {
                ++steps;
            }
            totalSlashed += _slashAccountDay(account, d, today_, matured, t, heldOverride, hasHeldOverride);
        }

        _reserve = t.reserve;
        _release.committed = uint128(t.committed);

        if (totalSlashed != 0) {
            uint256 sentDiv = _sendToDividend(totalSlashed / 2);
            uint256 toPool;
            unchecked {
                toPool = totalSlashed - sentDiv;
                _reserve += toPool;
            }
            if (_phased && today_ < _phaseEnd) {
                _boostActivePhaseDaily(today_, toPool);
            } else {
                _rollYear();
                _topUpTodayBudget(today_);
            }
            emit UnvestedSlashedOnSell(account, totalSlashed, toPool, sentDiv);
        }
    }

    function _slashAccountDay(
        address account,
        uint256 d,
        uint256 today_,
        bool matured,
        Totals memory t,
        uint256 heldOverride,
        bool hasHeldOverride
    ) private returns (uint256 slashed) {
        AccountDay memory a = _accountDays[account][d];
        if (a.voided) return 0;
        if (d >= today_) {
            if (_effectiveVestDays() != 0) {
                _preSettleSlashes[account][d] = 1;
            }
            return 0;
        }
        if (matured) {
            if (!a.claimed) {
                uint256 liveHeld = hasHeldOverride ? heldOverride : _nonFlashHeld(account);
                uint256 curScaled = liveHeld >> heldShift;
                if (curScaled < a.heldScaled) _accountDays[account][d].heldScaled = uint80(curScaled);
                _preSettleSlashes[account][d] = 3;
            }
            return 0;
        }
        if (!a.claimed) {
            if (t.price == 0) t.price = _tryPrice();
            Day memory day = _days[d];
            uint256 denomPreview = _denominators[d] == 0 ? _denominator(d, day.loss) : _denominators[d];
            (bool ok,,) = t.price == 0 ? (false, 0, 0) : _tryReward(a, day, denomPreview, t.price);
            if (!ok) {
                uint256 liveHeld = hasHeldOverride ? heldOverride : _nonFlashHeld(account);
                uint256 curScaled = liveHeld >> heldShift;
                if (curScaled < a.heldScaled) _accountDays[account][d].heldScaled = uint80(curScaled);
                _preSettleSlashes[account][d] = 1;
                if (_vestCheckpoints[account][d].fromTs == 0) {
                    _vestCheckpoints[account][d].fromTs = uint64(block.timestamp);
                }
                return 0;
            }
            uint256 settledR = _settleCore(account, a, d, t, heldOverride, hasHeldOverride);
            _owed += settledR;
            _accountDays[account][d].claimed = true;
            _vests[account][d] = Vest(uint128(settledR), 0);
            _emitRewardClaimed(account, d, settledR);
        }
        Vest memory v = _vests[account][d];
        uint256 floorVested = _max(_vestedOf(account, d, v.reward), v.paid);
        if (v.reward > floorVested) {
            _preSettleSlashes[account][d] = 2;
            unchecked {
                slashed = (uint256(v.reward) - floorVested) / 2;
                if (slashed != 0) {
                    v.reward -= uint128(slashed);
                    _vests[account][d] = v;
                    _vestCheckpoints[account][d] = VestCheckpoint(uint128(floorVested), uint64(block.timestamp));
                    _owed -= slashed;
                }
            }
        }
    }

    function _emitDayOpened(uint256 day, uint256 budget) internal {
        bytes32 sig = keccak256("DayOpened(uint256,uint256)");
        assembly ("memory-safe") {
            mstore(0x00, budget)
            log2(0x00, 0x20, sig, day)
        }
    }

    function _emitDaySettled(uint256 day, uint256 lossUsdc, uint256 denominator, uint256 uncommit) internal {
        bytes32 sig = keccak256("DaySettled(uint256,uint256,uint256,uint256)");
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, lossUsdc)
            mstore(add(m, 0x20), denominator)
            mstore(add(m, 0x40), uncommit)
            log2(m, 0x60, sig, day)
        }
    }

    function _emitRewardClaimed(address account, uint256 day, uint256 tokens) internal {
        bytes32 sig = keccak256("RewardClaimed(address,uint256,uint256)");
        assembly ("memory-safe") {
            mstore(0x00, tokens)
            log3(0x00, 0x20, sig, and(account, 0xffffffffffffffffffffffffffffffffffffffff), day)
        }
    }

    function _emitYearRolled(uint256 year, uint256 yearStartRes, uint256 dailyRel) internal {
        bytes32 sig = keccak256("YearRolled(uint256,uint256,uint256)");
        assembly ("memory-safe") {
            let m := mload(0x40)
            mstore(m, yearStartRes)
            mstore(add(m, 0x20), dailyRel)
            log2(m, 0x40, sig, year)
        }
    }

    function _dailyReleaseView() internal view returns (uint256) {
        if (_phased) {
            uint256 d = block.timestamp / DAY;
            if (d >= _phaseEnd && _queuedAmount != 0) {
                (uint32 qDays, uint16 qDecay) = _resolvedQueuedSchedule();
                return _calcPhaseDaily(_free(_reserve, _release.committed) + uint256(_queuedAmount), qDays, qDecay);
            }
            (uint256 daily,) = _decayedDaily(_release.daily, d);
            if (d < _phaseEnd) return daily;
            return _min(daily, uint256(_days[d].budget) + _free(_reserve, _release.committed));
        }
        return _previewYear() ? (_free(_reserve, _release.committed) * _yearRateBps) / 10000 / 365 : _release.daily;
    }
}
