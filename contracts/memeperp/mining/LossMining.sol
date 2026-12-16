// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {ILossMining, MiningParams, MiningLimits} from "../interfaces/ILossMining.sol";
import {IMarketRegistry} from "../interfaces/IMarketRegistry.sol";
import {ITokenObserver} from "../interfaces/ITokenObserver.sol";
import {LossMiningBase, IProjectRegistryMining, ICoinDaysDividendMining, IUsdPriceSource} from "./LossMiningBase.sol";
import {LossMiningOps} from "./LossMiningOps.sol";

/// @notice Unified per-project token incentive contract (one EIP-1167 clone per project):
///   1) Multi-market Perp LossMining (`onRealizedPnl` across all project markets sharing OLV, T+1 daily settlement,
///      linear vesting, phased schedules);
///   2) 7-day 1.2x compounding holder coin-day weights (`ITokenObserver` / `CoinDaysWeights`);
///   3) Atomic sell / outbound-transfer handling inside a single storage domain: resets 100% of sender's coin-day
///      weight to 0 and slashes 50% of unvested LossMining rewards (preserving 100% of matured rewards) with zero
///      cross-contract `tstore/tload` hooks.
contract LossMining is LossMiningBase, ILossMining, ITokenObserver {
    address private immutable _ops;

    uint256 public constant FULL_HOLD = _FULL_HOLD;
    uint256 public constant MAX_DECAY_BPS = 9900;
    uint256 public constant DEFAULT_MAX_DURATION = _DEFAULT_MAX_DURATION;
    uint256 public constant CAP_DAYS = _CAP_DAYS;
    uint256 public constant BASE_MULTIPLIER_E6 = _BASE_MULTIPLIER_E6;
    uint256 public constant MAX_MULTIPLIER_E6 = _MAX_MULTIPLIER_E6;

    constructor(
        IMarketRegistry registry_,
        address oracle_,
        MiningParams memory p,
        address factory_,
        MiningLimits memory l,
        uint64 bonusDuration_
    )
        LossMiningBase(
            registry_,
            oracle_,
            p,
            factory_,
            l,
            bonusDuration_ == 0 ? uint64(_DEFAULT_MAX_DURATION) : bonusDuration_
        )
    {
        uint64 dur = bonusDuration_ == 0 ? uint64(_DEFAULT_MAX_DURATION) : bonusDuration_;
        _ops = address(new LossMiningOps(registry_, oracle_, p, factory_, l, dur));
    }

    function _delegateOps() private {
        address target = _ops;
        assembly ("memory-safe") {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), target, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(ok) { revert(0, returndatasize()) }
            return(0, returndatasize())
        }
    }

    function _delegateOpsView() private view {
        function() internal fn = _delegateOps;
        function() internal view viewFn;
        assembly ("memory-safe") {
            viewFn := fn
        }
        viewFn();
    }

    // ---- Initialization & Configuration ----

    function initializeConfig(address market_, IERC20 token_) external {
        if (msg.sender != _factory) revert NotFactory();
        if (_market != address(0)) revert AlreadyInitialized();
        if (market_ == address(0) || address(token_) == address(0)) revert ZeroAddress();
        if (_token != address(0) && _token != address(token_)) revert BadParams();
        _market = market_;
        _token = address(token_);
    }

    function configurePricing(address quote, address usdSource, uint64 maxAge) external {
        if (msg.sender != _factory) revert NotFactory();
        if (_pricingSet) revert PricingAlreadySet();
        if (usdSource == address(0) || usdSource.code.length == 0 || maxAge == 0) revert BadParams();
        if (quote != address(0) && quote.code.length == 0) revert BadParams();
        uint256 d = quote == address(0) ? 18 : _static0(quote, IERC20Metadata.decimals.selector, 50_000);
        if (d > 18) revert BadParams();
        quoteAsset = quote;
        _pricingSet = true;
        quoteUsdSource = IUsdPriceSource(usdSource);
        quoteMaxAge = maxAge;
        quoteDecimals = uint8(d);
    }

    function configureProject(address registry_, bool linkDividend_) external {
        if (msg.sender != _factory) revert NotFactory();
        if (hasProject) revert AlreadyInitialized();
        if (registry_ == address(0)) revert ZeroAddress();
        hasProject = true;
        projectRegistry = registry_;
        dividendLinked = linkDividend_;
        address tok = _token;
        uint256 tokDec = _static0(tok, IERC20Metadata.decimals.selector, 25_000);
        if (tokDec == 0) tokDec = 18;
        heldShift = tokDec > 9 && tokDec <= 36 ? uint8((tokDec - 9) * 3) : 0;
        if (_observerInitialized) {
            coinDaysWeights = address(this);
            _lossMining = address(this);
            return;
        }
        address div = address(uint160(_static1(registry_, IProjectRegistryMining.dividendOf.selector, tok, 50_000)));
        if (div != address(0)) {
            address w = address(uint160(_static1(div, ICoinDaysDividendMining.weightsOf.selector, tok, 50_000)));
            coinDaysWeights = w;
            if (w == address(this)) _lossMining = address(this);
        }
        if (coinDaysWeights == address(0) && tok.code.length > 0) {
            (bool ok, bytes memory ret) = tok.staticcall{gas: 50_000}(abi.encodeWithSignature("tokenObservers()"));
            if (ok && ret.length >= 96) {
                address[] memory obs = abi.decode(ret, (address[]));
                if (obs.length > 0 && obs[0] != address(0)) {
                    coinDaysWeights = obs[0];
                    if (obs[0] == address(this)) _lossMining = address(this);
                }
            }
        }
    }

    function _onlyFactoryFresh() private view {
        if (msg.sender != _factory) revert NotFactory();
        if (_initialized) revert AlreadyInitialized();
    }

    function configurePhase(address operator, uint32 days_, uint16 decayBps_) external {
        _onlyFactoryFresh();
        if (operator == address(0)) revert ZeroAddress();
        _checkPhaseSchedule(days_, decayBps_);
        _phaseOperator = operator;
        _phased = true;
        _phaseEnd = days_;
        _phaseDays = days_;
        _decayBps = decayBps_;
    }

    /// @notice One-time per-pool linear vesting period (0..15 days), set by factory before initialization.
    /// Immutable once set or initialized. 0 = full immediate release on T+1 settlement (no sell-slash).
    function configureVestDays(uint8 vestDays_) external {
        _onlyFactoryFresh();
        if (_poolVestDaysSet) revert AlreadyInitialized();
        if (vestDays_ > MAX_USER_VEST_DAYS) revert BadParams();
        _poolVestDays = vestDays_;
        _poolVestDaysSet = true;
    }

    function _selfBal() private view returns (uint256) {
        return _static1(_token, IERC20.balanceOf.selector, address(this), 50_000);
    }

    function initialize(uint256 amount) external nonReentrant {
        _onlyFactoryFresh();
        uint256 before = _selfBal();
        _safeTransferFrom(_token, _factory, address(this), amount);
        _initialize(_selfBal() - before);
    }

    function initializeFromBalance(uint256 amount) external nonReentrant {
        _onlyFactoryFresh();
        if (_selfBal() < amount) revert BadParams();
        _initialize(amount);
    }

    function _initialize(uint256 amount) private {
        if (amount > type(uint128).max) revert BadParams();
        _initialized = true;
        _startTime = uint64(block.timestamp);
        uint256 today_ = block.timestamp / DAY;
        settleCursor = uint32(today_);
        _reserve = amount;
        _yearStartReserve = amount;
        if (_phased) {
            if (_phaseDays == 0) _phaseDays = _phaseEnd;
            _startPhase(today_, _phaseDays, _decayBps, amount);
            return;
        }
        _release.daily = _u128((amount * _yearRateBps) / 10000 / 365);
        emit YearRolled(0, amount, _release.daily);
    }

    // ---- Hot-Path Loss Recording (MemePerpCallback <= 148k gas budget) ----

    function onRealizedPnl(address account, int256 pnl, uint256 holdSeconds, bytes32 positionKey, uint256 feeUsdc)
        external
        override
    {
        if (msg.sender != address(uint160(_static0(address(_registry), IMarketRegistry.callback.selector, 25_000)))) {
            revert NotCallback();
        }
        if (!_initialized || account == address(0) || pnl >= 0) return;
        uint256 rawLoss = uint256(-pnl);
        if (holdSeconds < _minHoldSeconds) {
            emit LossIgnored(account, positionKey, rawLoss, 1);
            return;
        }
        unchecked {
            uint256 loss = holdSeconds >= _FULL_HOLD
                ? rawLoss
                : (
                    rawLoss <= type(uint128).max
                        ? (rawLoss * holdSeconds) / _FULL_HOLD
                        : _mulDiv(rawLoss, holdSeconds, _FULL_HOLD)
                );
            if (loss == 0) {
                emit LossIgnored(account, positionKey, rawLoss, 1);
                return;
            }
            uint256 d = block.timestamp / DAY;
            _rollYear();
            _recordLoss(account, d, loss, feeUsdc);
            emit LossRecorded(account, positionKey, d, loss, feeUsdc, holdSeconds);
        }
    }

    function _recordLoss(address account, uint256 d, uint256 loss, uint256 feeUsdc) private {
        Day memory day = _days[d];
        if (!day.opened) {
            day.budget = uint128(_openDay(d));
            day.opened = true;
        }
        AccountDay memory a = _accountDays[account][d];
        uint256 before = _counted(a);
        if (a.loss == 0) _dayList[account].push(d);
        unchecked {
            uint256 cappedAdd = _min(loss, type(uint80).max - a.loss);
            if (_holdingTracked() && (a.loss == 0 || cappedAdd != 0)) {
                uint256 curScaled = _min(_nonFlashHeld(account) >> heldShift, type(uint80).max);
                a.heldScaled = uint80(
                    a.loss == 0
                        ? curScaled
                        : (uint256(a.heldScaled) * a.loss + curScaled * cappedAdd) / (uint256(a.loss) + cappedAdd)
                );
            }
            a.loss += uint80(cappedAdd);
            a.fees = uint80(_min(uint256(a.fees) + _min(feeUsdc, type(uint80).max), type(uint80).max));
            _accountDays[account][d] = a;
            uint256 afterCounted = _counted(a);
            if (afterCounted > before) day.loss += uint120(afterCounted - before);
        }
        _days[d] = day;
    }

    function _openDay(uint256 d) private returns (uint256 budget) {
        if (_phased && d >= _phaseEnd && _queuedAmount != 0) {
            _activateQueuedPhaseIfReady(d);
        }
        Release memory rel = _release;
        budget = _phased ? _phaseDaily(d, rel) : rel.daily;
        uint256 res = _reserve;
        uint256 free = res > rel.committed ? res - rel.committed : 0;
        if (budget > free) budget = free;
        rel.committed += uint128(budget);
        _release = rel;
        emit DayOpened(d, budget);
    }

    // ---- Claims ----

    function claim(address to) external override nonReentrant returns (uint256 tokens) {
        return _claim(msg.sender, to);
    }

    function claimDay(address to, uint256 d) external nonReentrant returns (uint256 tokens) {
        _checkClaimArgs(to);
        if (d >= block.timestamp / DAY || _accountDays[msg.sender][d].loss == 0) revert NothingToClaim();
        Totals memory t = Totals(0, _reserve, _release.committed);
        tokens = _claimDay(msg.sender, d, t);
        _finishClaim(msg.sender, to, tokens, t);
    }

    function _checkClaimArgs(address to) private view {
        _onlyInit();
        if (!_validRecipient(to)) revert ZeroAddress();
    }

    function _finishClaim(address account, address to, uint256 tokens, Totals memory t) private {
        _reserve = t.reserve;
        _release.committed = uint128(t.committed);
        _rollYear();
        if (tokens != 0) _safeTransfer(_token, to, tokens);
        emit MiningClaimed(account, to, tokens);
    }

    function _claim(address account, address to) private returns (uint256 tokens) {
        _checkClaimArgs(to);
        uint256[] storage list = _dayList[account];
        uint256 i = _claimCursor[account];
        uint256 cursor = i;
        uint256 end = _min(list.length, i + MAX_CLAIM);
        uint256 current = block.timestamp / DAY;
        Totals memory t = Totals(0, _reserve, _release.committed);
        for (; i < end; ) {
            uint256 d = list[i];
            if (d >= current) break;
            tokens += _claimDay(account, d, t);
            unchecked {
                if (cursor == i && _dayDone(account, d)) cursor = i + 1;
                ++i;
            }
        }
        _claimCursor[account] = cursor;
        _finishClaim(account, to, tokens, t);
    }

    function _dayDone(address account, uint256 d) private view returns (bool) {
        if (_accountDays[account][d].voided) return true;
        Vest memory v = _vests[account][d];
        return v.paid == v.reward;
    }

    function _validRecipient(address to) private view returns (bool) {
        if (to == address(0)) return false;
        uint256 size = to.code.length;
        if (size == 0) return true;
        if (size != 23) return false;
        uint256 word;
        assembly ("memory-safe") {
            extcodecopy(to, 0, 0, 23)
            word := mload(0)
        }
        return word >> 232 == 0xef0100;
    }

    function _claimDay(address account, uint256 d, Totals memory t) private returns (uint256 paid) {
        AccountDay memory a = _accountDays[account][d];
        if (a.voided) return 0;
        Vest memory v = _vests[account][d];
        if (!a.claimed) {
            v.reward = uint128(_settleCore(account, a, d, t, 0, false));
            _owed += v.reward;
            _accountDays[account][d].claimed = true;
            emit RewardClaimed(account, d, v.reward);
        }
        uint256 vested = _vestedOf(account, d, v.reward);
        if (vested > v.paid) {
            unchecked {
                paid = vested - v.paid;
            }
            v.paid = uint128(vested);
            _owed -= paid;
        }
        _vests[account][d] = v;
    }

    // ---- Delegated CoinDaysWeights + Operator / Keeper / Warden Entrypoints ----

    fallback() external {
        _delegateOps();
    }

    function createTokenObserver(address[] calldata) external returns (address) {
        _delegateOps();
    }

    function setExcluded(address, bool) external {
        _delegateOps();
    }

    function syncAccount(address) external returns (bool) {
        _delegateOps();
    }

    function isTokenPool(address) external view returns (bool out) {
        out;
        _delegateOpsView();
    }

    function bindLossMining(address) external {
        _delegateOps();
    }

    function snapshot() external returns (uint64, uint256) {
        _delegateOps();
    }

    function onBalanceChange(address, address, uint256) external override returns (bytes4) {
        _delegateOps();
    }

    function currentWeight(address) external view returns (uint256 out) {
        out;
        _delegateOpsView();
    }

    function totalWeight() external view returns (uint256 out) {
        out;
        _delegateOpsView();
    }

    function weightAt(address, uint64) external view returns (uint256 out) {
        out;
        _delegateOpsView();
    }

    function setPhaseOperator(address) external {
        _delegateOps();
    }

    function addPhase(uint256, uint32, uint16) external {
        _delegateOps();
    }

    function prepareNextPhase(uint256, uint32, uint16) external {
        _delegateOps();
    }

    function contributeNextPhase(uint256) external {
        _delegateOps();
    }

    function sponsorCurrentPhase(uint256) external {
        _delegateOps();
    }

    function settleDay(uint256 d) external override nonReentrant returns (uint256 unallocatedReturned) {
        _onlyInit();
        unallocatedReturned = _settleEndedDay(d);
        _rollYear();
    }

    function settleDays(uint256[] calldata days_) external override nonReentrant returns (uint256 totalReturned) {
        _onlyInit();
        for (uint256 i = 0; i < days_.length; ) {
            totalReturned += _settleEndedDay(days_[i]);
            unchecked {
                ++i;
            }
        }
        _rollYear();
    }

    function needsSync() external view override returns (bool shouldSync, uint256 unsettledFrom, bool shouldRollPhase) {
        if (!_initialized) return (false, 0, false);
        uint256 today_ = block.timestamp / DAY;
        uint256 cursor = settleCursor;
        unsettledFrom = cursor;
        uint256 scanEnd = _min(today_, cursor + 35);
        bool hasUnsettled;
        uint256 estReclaim;
        for (uint256 d = cursor; d < scanEnd; ) {
            if (_days[d].opened && _denominators[d] == 0) {
                if (!hasUnsettled) {
                    hasUnsettled = true;
                    unsettledFrom = d;
                }
                Day memory day = _days[d];
                uint256 denom = _denominator(d, day.loss);
                unchecked {
                    estReclaim += day.budget - (uint256(day.budget) * day.loss) / denom;
                }
            }
            unchecked {
                ++d;
            }
        }
        uint256 freeAfter = _free(_reserve, _release.committed) + estReclaim;
        bool queuedReady = _phased && today_ >= _phaseEnd && _queuedAmount != 0;
        shouldRollPhase = _phased && today_ >= _phaseEnd && (freeAfter > 0 || queuedReady);
        bool todayNeedsTopUp;
        if (_days[today_].opened && _denominators[today_] == 0 && freeAfter > 0) {
            uint256 target = _dailyReleaseView();
            if (estReclaim != 0 && _phased && today_ >= _phaseEnd && !queuedReady) {
                (uint256 daily,) = _decayedDaily(_release.daily, today_);
                target = _min(daily, uint256(_days[today_].budget) + freeAfter);
            }
            if (_days[today_].budget < target) todayNeedsTopUp = true;
        }
        shouldSync = hasUnsettled || todayNeedsTopUp || queuedReady || (cursor + 30 <= today_);
    }

    function syncDaily(uint256 maxDays) external override nonReentrant returns (uint256 totalReturned, bool phaseRolled) {
        _onlyInit();
        if (maxDays == 0) maxDays = 35;
        uint256 today_ = block.timestamp / DAY;
        uint256 cursor = settleCursor;
        uint256 steps;
        while (cursor < today_ && steps < maxDays) {
            if (_days[cursor].opened && _denominators[cursor] == 0) {
                totalReturned += _settleEndedDay(cursor);
            }
            unchecked {
                ++cursor;
                ++steps;
            }
        }
        if (cursor != settleCursor) settleCursor = uint32(cursor);
        bool activatedNow = _activateQueuedPhaseIfReady(today_);
        if (!activatedNow && totalReturned != 0 && _phased && today_ < _phaseEnd && _phaseEnd == today_ + _phaseDays) {
            uint256 free = _free(_reserve, _release.committed);
            bool todayOpen = _days[today_].opened && _denominators[today_] == 0;
            uint256 poolForRem = todayOpen ? free + uint256(_days[today_].budget) : free;
            _release.daily = _u128(_calcPhaseDaily(poolForRem, _phaseDays, _decayBps));
        }
        _rollYear();
        _topUpTodayBudget(today_);
        phaseRolled = activatedNow || (_phased && today_ >= _phaseEnd && (_reserve > _release.committed));
    }

    function onTokenSold(address) external {
        _delegateOps();
    }

    function onTokenSoldWithHeld(address, uint256) external {
        _delegateOps();
    }

    function voidDay(address, uint256) external {
        _delegateOps();
    }

    function restoreDay(address, uint256) external {
        _delegateOps();
    }

    // ---- Coin-Days & Mining Views ----

    function maxDuration() external view returns (uint64) {
        return _maxDuration;
    }

    function bonusDuration() external view returns (uint64) {
        return _maxDuration;
    }

    function slotSeconds() external view returns (uint64) {
        return _slotSeconds;
    }

    function unitWeight() external view returns (uint256) {
        uint256 p = _slotSeconds;
        return _BASE_MULTIPLIER_E6 * p * p;
    }

    function weightRulesVersion() external pure returns (uint256) {
        return 5;
    }

    function token() external view override returns (address) {
        return _token;
    }

    function revenue() external view returns (address) {
        return _revenue;
    }

    function lossMining() external view returns (address) {
        return _lossMining;
    }

    function excluded(address account) external view returns (bool) {
        return _excluded[account];
    }

    function snapshotCount() external view returns (uint64) {
        return _snapshotCount;
    }

    function snapshots(uint64 id) external view returns (uint64 at, uint256 totalWeight_) {
        Snapshot memory s = _snapshots[id];
        return (s.at, s.totalWeight);
    }

    function eligibleSupply() external view returns (uint256) {
        return _eligibleSupply;
    }

    function cycleStartOf(address account) external view returns (uint64) {
        if (_excluded[account]) return 0;
        UserState storage u = _users[account];
        return u.balance == 0 ? 0 : u.cycleStart;
    }

    function firstWeightSnapshot(address account) external view returns (uint64) {
        uint64 f = _users[account].firstSnap;
        return f == 0 ? _snapshotCount + 1 : f;
    }

    function nonFlashBalance(address account) external view returns (uint256) {
        return _nonFlashBalanceInternal(account);
    }

    function registry() external view returns (IMarketRegistry) {
        return _registry;
    }

    function oracle() external view returns (address) {
        return _oracle;
    }

    function factory() external view returns (address) {
        return _factory;
    }

    function yearRateBps() external view returns (uint256) {
        return _yearRateBps;
    }

    function minHoldSeconds() external view returns (uint256) {
        return _minHoldSeconds;
    }

    function rewardCapBps() external view returns (uint256) {
        return _rewardCapBps;
    }

    function feeCapBps() external view returns (uint256) {
        return _feeCapBps;
    }

    function accountDayCapUsdc() external view returns (uint256) {
        return _accountDayCapUsdc;
    }

    function vestDays() external view returns (uint256) {
        return _effectiveVestDays();
    }

    function minDayLossUsdc() external view returns (uint256) {
        return _minDayLossUsdc;
    }

    function warden() external view returns (address) {
        return _warden;
    }

    function market() external view returns (address) {
        return _market;
    }

    function pricingSet() external view returns (bool) {
        return _pricingSet;
    }

    function initialized() external view returns (bool) {
        return _initialized;
    }

    function startTime() external view returns (uint64) {
        return _startTime;
    }

    function phased() external view returns (bool) {
        return _phased;
    }

    function phaseEnd() external view returns (uint32) {
        return _phaseEnd;
    }

    function phaseCount() external view returns (uint32) {
        return _phaseCount;
    }

    function monthEnd() external view returns (uint32) {
        return _monthEnd;
    }

    function decayBps() external view returns (uint16) {
        return _decayBps;
    }

    function phaseDays() external view returns (uint32) {
        return _phaseDays;
    }

    function claimCursor(address account) external view returns (uint256) {
        return _claimCursor[account];
    }

    function owed() external view returns (uint256) {
        return _owed;
    }

    function queuedAmount() external view returns (uint128) {
        return _queuedAmount;
    }

    function phaseOperator() external view returns (address) {
        return _phaseOperator;
    }

    function today() public view override returns (uint256) {
        return block.timestamp / DAY;
    }

    function reserve() public view override returns (uint256) {
        return _reserve;
    }

    function yearStartReserve() public view override returns (uint256) {
        return _previewYear() ? _free(_reserve, _release.committed) : _yearStartReserve;
    }

    function dailyRelease() public view override returns (uint256) {
        return _dailyReleaseView();
    }

    function phaseDaysLeft() external view returns (uint256) {
        uint256 today_ = block.timestamp / DAY;
        if (!_phased) return 0;
        if (today_ < _phaseEnd) return _phaseEnd - today_;
        if (_queuedAmount != 0) {
            (uint32 qDays,) = _resolvedQueuedSchedule();
            return qDays;
        }
        return 0;
    }

    function committed() external view returns (uint256) {
        return _release.committed;
    }

    function dayDenominator(uint256 d) external view returns (uint256 lossUsdc, uint256 avgLossUsdc, uint256 denominator) {
        lossUsdc = _days[d].loss;
        avgLossUsdc = _avgLoss(d);
        denominator = _denominators[d];
        if (denominator == 0) denominator = _denominator(d, lossUsdc);
    }

    function dayInfo(uint256 d) external view override returns (uint256 lossUsdc, uint256 budget) {
        Day memory day = _days[d];
        return (day.loss, day.budget);
    }

    function accountDay(address account, uint256 d)
        external
        view
        override
        returns (uint256 lossUsdc, uint256 feeUsdc, bool claimed)
    {
        AccountDay memory a = _accountDays[account][d];
        return (_counted(a), a.fees, a.claimed);
    }

    function accountDayDetail(address account, uint256 d)
        external
        view
        returns (uint256 lossUsdc, uint256 profitUsdc, uint256 reward, uint256 paid, bool settled, bool voided)
    {
        AccountDay memory a = _accountDays[account][d];
        Vest memory v = _vests[account][d];
        return (a.loss, 0, v.reward, v.paid, a.claimed, a.voided);
    }

    function rewardFor(address account, uint256 d) public view override returns (uint256) {
        if (!_initialized) return 0;
        AccountDay memory a = _accountDays[account][d];
        if (a.voided) return 0;
        if (a.claimed) return _vests[account][d].reward;
        uint256 price = _tryPrice();
        if (price == 0) return 0;
        Day memory day = _days[d];
        uint256 denominator = _denominators[d];
        if (denominator == 0) denominator = _denominator(d, day.loss);
        (bool ok,, uint256 r) = _tryReward(a, day, denominator, price);
        if (!ok) return 0;
        uint256 cap = _restoreCaps[account][d];
        if (cap != 0 && r > cap - 1) r = cap - 1;
        (, r) = _applyHoldingAndPreSlash(account, a, d, r, 0, false);
        return _min(r, _reserve);
    }

    function pending(address account) external view override returns (uint256 locked, uint256 claimable) {
        uint256[] storage list = _dayList[account];
        uint256 len = list.length;
        uint256 current = block.timestamp / DAY;
        for (uint256 i = _claimCursor[account]; i < len; ) {
            uint256 d = list[i];
            uint256 r = rewardFor(account, d);
            if (d >= current) {
                locked += r;
            } else {
                uint256 paid = _vests[account][d].paid;
                uint256 vested = _vestedOf(account, d, r);
                unchecked {
                    if (vested > paid) claimable += vested - paid;
                    uint256 m = _max(vested, paid);
                    if (r > m) locked += r - m;
                }
            }
            unchecked {
                ++i;
            }
        }
    }

    function dayCount(address account) external view returns (uint256) {
        return _dayList[account].length;
    }
}
