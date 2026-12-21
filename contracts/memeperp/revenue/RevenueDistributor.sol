// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.20;
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {IERC20, SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IMarketRegistry, MarketModules} from "../interfaces/IMarketRegistry.sol";
import {IChannelRebateVault, IChannelVaultMarketRegistry} from "../interfaces/IChannelRebateVault.sol";
import {Split, IFeeSource, IPoolDonator} from "../interfaces/IRevenueDistributor.sol";
import {ITokenPool} from "../interfaces/ITokenPool.sol";
import {IDividendTracker} from "../interfaces/IDividendTracker.sol";
import {IMemeToken} from "../interfaces/IMemeToken.sol";
import "./RevenueErrors.sol";

contract RevenueDistributor is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    uint256 public constant BPS = 10000;
    uint256 public constant PLATFORM_BPS = 2000;
    uint256 public constant MAX_REF_BPS = 4000;
    uint256 public constant SPLIT_DELAY = 7 days;
    uint256 public constant PARAM_DELAY = 7 days;
    uint32 public constant TWAP_WINDOW = 1800;
    // Sizing margin under the slippage budget; see _fillableBuyback.
    uint256 private constant CLIP_HEADROOM_BPS = 1;

    struct PlatformParams {
        uint256 maxBuybackUsdc;
        uint16 maxSlippageBps;
        uint256 minManualUsdc;
        uint32 manualCooldown;
    }
    IMarketRegistry public immutable registry;
    address public immutable perpMarket;
    IFeeSource public immutable feeSource;
    IPoolDonator public immutable donator;
    IERC20 public immutable usdc;
    Split private currentSplit;
    uint8 public autoIntervalHours;
    PlatformParams public platformParams;
    event ProfitFeeRecorded(address indexed trader, address indexed referrer, uint256 feeUsdc);
    event ChannelFeeRecorded(address indexed trader, bytes32 indexed channelTag, uint256 feeUsdc, uint256 channelRebate);
    event ChannelRebateSettled(address indexed vault, uint256 usdc);
    event RevenueCollected(
        uint256 total, uint256 platform, uint256 referral, uint256 lp, uint256 dev, uint256 hold, uint256 buy
    );
    event DividendTriggered(uint256 usdc);
    event BuybackExecuted(uint256 usdcSpent, uint256 tokensBurned, uint256 twapPrice);
    event SplitQueued(Split s, uint64 effectiveAt);
    event SplitApplied(Split s);
    event AutoIntervalSet(uint8 hours_);
    event DevClaimed(address indexed to, uint256 usdc);
    event ReferralClaimed(address indexed referrer, address indexed to, uint256 usdc);

    constructor(
        IMarketRegistry registry_,
        address market_,
        IFeeSource source_,
        IPoolDonator donator_,
        Split memory s,
        uint8 hours_,
        PlatformParams memory pp,
        address owner_
    ) {
        if (
            address(registry_) == address(0) || market_ == address(0) || address(source_) == address(0)
                || address(donator_) == address(0) || owner_ == address(0)
        ) revert ZeroAddress();
        registry = registry_;
        perpMarket = market_;
        feeSource = source_;
        donator = donator_;
        address asset = registry_.usdc();
        if (asset == address(0)) revert ZeroAddress();
        usdc = IERC20(asset);
        _validate(s, false);
        _validateInterval(hours_);
        _validateParams(pp);
        currentSplit = s;
        autoIntervalHours = hours_;
        platformParams = pp;
        _transferOwnership(owner_);
    }

    function split() external view returns (Split memory) {
        return currentSplit;
    }

    function _validate(Split memory s, bool official) private pure {
        if (
            s.refBps > MAX_REF_BPS || uint256(s.lpBps) + s.devBps + s.holdBps + s.buyBps != BPS
                || (official && (s.holdBps != 0 || s.buyBps != 0))
        ) revert BadSplit();
    }

    function _validateInterval(uint8 h) private pure {
        if (h != 4 && h != 6 && h != 8 && h != 12) revert BadInterval();
    }

    function _validateParams(PlatformParams memory pp) private pure {
        if (pp.maxSlippageBps >= BPS || pp.maxBuybackUsdc == 0) revert BadParams();
    }

    uint32 public round = 1;
    uint128 public refPending;
    int96 private fractionalDustBalance;
    mapping(uint32 => uint256) public scale;

    struct R {
        uint32 round;
        uint224 pending;
        uint256 claimable;
    }
    mapping(address => R) public refs;
    uint256 private aggregateDust;
    uint256 public channelPendingTotal;

    function onProfitFee(address trader, address referrer, uint256 feeUsdc) external {
        _onTradeFee(trader, referrer, bytes32(0), feeUsdc);
    }

    function onTradeFee(address trader, address referrer, bytes32 channelTag, uint256 feeUsdc) external {
        _onTradeFee(trader, referrer, channelTag, feeUsdc);
    }

    function _onTradeFee(address trader, address referrer, bytes32 channelTag, uint256 feeUsdc) private {
        if (msg.sender != registry.callback()) revert NotCallback();
        if (referrer == trader) referrer = address(0);
        emit ProfitFeeRecorded(trader, referrer, feeUsdc);
        if (feeUsdc == 0) return;
        if (referrer != address(0)) {
            R storage r = refs[referrer];
            uint32 currentRound = round;
            uint256 pending = r.pending;
            uint256 remainder = 0;
            if (r.round != currentRound) {
                if (pending != 0) {
                    uint256 factor = scale[r.round];
                    r.claimable += Math.mulDiv(pending, factor, 1e18);
                    remainder = mulmod(pending, factor, 1e18);
                }
                pending = 0;
            }
            uint256 amount = Math.mulDiv(feeUsdc, currentSplit.refBps, BPS);
            // Set the final packed account state without intermediate pending/round writes.
            r.round = currentRound;
            r.pending = (pending + amount).toUint224();
            refPending = (uint256(refPending) + amount).toUint128();
            fractionalDustBalance += int96(int256(remainder));
        }
        address chVault = _channelVault();
        if (chVault != address(0)) {
            uint16 maxRoomBps = uint16(BPS - PLATFORM_BPS - currentSplit.refBps);
            try IChannelRebateVault(chVault).recordPerpFee(trader, channelTag, address(usdc), feeUsdc, maxRoomBps)
            returns (uint256 chRebate) {
                if (chRebate != 0 && chRebate <= Math.mulDiv(feeUsdc, maxRoomBps, BPS)) {
                    channelPendingTotal += chRebate;
                    emit ChannelFeeRecorded(trader, channelTag, feeUsdc, chRebate);
                }
            } catch {}
        }
    }

    function _channelVault() private view returns (address vault) {
        try IChannelVaultMarketRegistry(address(registry)).channelRebateVault() returns (address v) {
            vault = v;
        } catch {}
    }

    function refDust() public view returns (uint256) {
        return aggregateDust + (fractionalDustBalance > 0 ? uint96(fractionalDustBalance) / 1e18 : 0);
    }

    function referralClaimable(address account) public view returns (uint256) {
        R storage r = refs[account];
        return r.claimable + (r.round < round ? Math.mulDiv(r.pending, scale[r.round], 1e18) : 0);
    }

    function claimReferral(address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert ZeroAddress();
        R storage r = refs[msg.sender];
        amount = r.claimable;
        uint256 dust = 0;
        if (r.round < round) {
            uint256 factor = scale[r.round];
            amount += Math.mulDiv(r.pending, factor, 1e18);
            dust += mulmod(r.pending, factor, 1e18);
            r.pending = 0;
            r.round = round;
        }
        fractionalDustBalance += int96(int256(dust));
        r.claimable = 0;
        if (amount != 0) usdc.safeTransfer(to, amount);
        emit ReferralClaimed(msg.sender, to, amount);
    }

    uint256 public devClaimable;
    uint256 public dividendPool;
    uint256 public buybackPool;
    uint64 private lastCollectAt;
    uint64 private lastDividendAt;
    uint64 private lastBuybackAt;

    function lastRun() external view returns (uint64 collectAt, uint64 dividendAt, uint64 buybackAt) {
        return (lastCollectAt, lastDividendAt, lastBuybackAt);
    }

    function pendingRevenue() public view returns (uint256 amount) {
        MarketModules memory m = registry.modules(perpMarket);
        amount = feeSource.pending(perpMarket);
        if (m.tokenPool != address(0)) amount += ITokenPool(m.tokenPool).accruedFee();
    }

    function _modules() private view returns (MarketModules memory m) {
        m = registry.modules(perpMarket);
        if (m.perpMarket != perpMarket || m.distributor != address(this)) revert UnknownMarket();
        _validate(currentSplit, m.official);
    }

    function collect() external nonReentrant returns (uint256 total) {
        _checkGate(0);
        MarketModules memory m = _modules();
        total = refDust();
        aggregateDust = 0;
        if (fractionalDustBalance >= 1e18) fractionalDustBalance %= 1e18;
        total += feeSource.pull(perpMarket);
        if (m.tokenPool != address(0)) total += ITokenPool(m.tokenPool).skimFee();
        lastCollectAt = uint64(block.timestamp);
        if (total == 0 && refPending == 0 && channelPendingTotal == 0) {
            emit RevenueCollected(0, 0, 0, 0, 0, 0, 0);
            return 0;
        }
        uint256 platform = Math.mulDiv(total, PLATFORM_BPS, BPS);
        uint256 referral = Math.min(refPending, total - platform);
        {
            uint256 factor = refPending == 0 ? 1e18 : Math.mulDiv(referral, 1e18, refPending);
            scale[round] = factor;
            // Shared packed round/pending/fraction slot keeps callback dust accounting bounded.
            fractionalDustBalance -= int96(int256(mulmod(refPending, factor, 1e18)));
            aggregateDust = referral - Math.mulDiv(refPending, factor, 1e18);
            round++;
            refPending = 0;
        }
        uint256 channelPaid = _popChannelRebate(total - platform - referral);
        uint256 rest = total - platform - referral - channelPaid;
        Split memory s = currentSplit;
        uint256 dv = Math.mulDiv(rest, s.devBps, BPS);
        uint256 hd = Math.mulDiv(rest, s.holdBps, BPS);
        uint256 bb = Math.mulDiv(rest, s.buyBps, BPS);
        uint256 lp = rest - dv - hd - bb;
        devClaimable += dv;
        dividendPool += hd;
        buybackPool += bb;
        {
            address treasury = registry.platformTreasury();
            if (treasury == address(0)) revert ZeroAddress();
            if (platform != 0) usdc.safeTransfer(treasury, platform);
        }
        if (channelPaid != 0) _payChannelRebate(channelPaid);
        if (lp != 0) {
            usdc.forceApprove(address(donator), lp);
            donator.donate(perpMarket, lp);
        }
        emit RevenueCollected(total, platform, referral, lp, dv, hd, bb);
    }

    function _popChannelRebate(uint256 afterRef) private returns (uint256 channelPaid) {
        uint256 chPending = channelPendingTotal;
        if (chPending == 0) return 0;
        channelPendingTotal = 0;
        if (afterRef != 0 && _channelVault() != address(0)) {
            channelPaid = chPending < afterRef ? chPending : afterRef;
        }
    }

    function _payChannelRebate(uint256 channelPaid) private {
        address chVault = _channelVault();
        if (chVault == address(0)) return;
        usdc.safeTransfer(chVault, channelPaid);
        try IChannelRebateVault(chVault).distributeSource(address(usdc), channelPaid) {} catch {}
        emit ChannelRebateSettled(chVault, channelPaid);
    }

    function _checkGate(uint8 which) private view {
        uint256 last = which == 0 ? lastCollectAt : which == 1 ? lastDividendAt : lastBuybackAt;
        if (block.timestamp >= last + uint256(autoIntervalHours) * 1 hours) return;
        PlatformParams memory pp = platformParams;
        if (block.timestamp < last + pp.manualCooldown) revert TooEarly();
        if (which == 0 && pendingRevenue() < pp.minManualUsdc) revert TooEarly();
    }

    function distributeDividend() external nonReentrant returns (uint256 amount) {
        _checkGate(1);
        MarketModules memory m = _modules();
        lastDividendAt = uint64(block.timestamp);
        if (!m.official) amount = dividendPool;
        if (amount != 0) {
            if (m.dividend == address(0)) revert ZeroAddress();
            dividendPool = 0;
            usdc.forceApprove(m.dividend, amount);
            IDividendTracker(m.dividend).distribute(amount);
        }
        emit DividendTriggered(amount);
    }

    function buyback() external nonReentrant returns (uint256 spent, uint256 burned) {
        _checkGate(2);
        MarketModules memory m = _modules();
        lastBuybackAt = uint64(block.timestamp);
        if (m.official || buybackPool == 0) {
            emit BuybackExecuted(0, 0, 0);
            return (0, 0);
        }
        if (m.tokenPool == address(0) || m.token == address(0)) revert ZeroAddress();
        PlatformParams memory pp = platformParams;
        spent = Math.min(buybackPool, pp.maxBuybackUsdc);
        // Live 1e36 price, not the pre-trade twap(1800) cache. That cache is the
        // mining snapshot and stays put until the next swap, so a buyback would
        // keep pricing itself against the floor it just traded through.
        uint256 twE36 = ITokenPool(m.tokenPool).twapE36(TWAP_WINDOW);
        if (twE36 == 0) {
            emit BuybackExecuted(0, 0, 0);
            return (0, 0);
        }
        uint256 fee = ITokenPool(m.tokenPool).feeBps();
        if (fee > BPS) revert BadParams();
        // Oversized spends walk the constant-product spot through minOut and the
        // catch below reverts the whole buyback, stranding buybackPool. Clip to the
        // largest input whose quote still clears minOut. quoteBuy and minOut both
        // already take the pool fee, so the fee is not subtracted from the slippage
        // budget again. The remainder stays in buybackPool. A zero cap still reverts
        // SlippageTooHigh: nothing is fillable inside the slippage budget.
        spent = _fillableBuyback(m.tokenPool, twE36, fee, pp.maxSlippageBps, spent);
        if (spent == 0) revert SlippageTooHigh();
        // minOut = floor(spent·(BPS−fee)·(BPS−slip)·1e36 / (twE36·BPS·BPS)).
        // factor ≤ 1e8 and factor·1e28 ≤ 1e36, so one mulDiv is the exact floor.
        // When twE36 = tw·1e18 this matches floor(spent·1e18·factor / (tw·1e8)).
        uint256 factor = (BPS - fee) * (BPS - pp.maxSlippageBps);
        uint256 minOut = Math.mulDiv(spent, factor * 1e28, twE36);
        buybackPool -= spent;
        usdc.forceApprove(m.tokenPool, spent);
        try ITokenPool(m.tokenPool).buy(spent, minOut, address(this), block.timestamp) returns (uint256 out) {
            IMemeToken(m.token).burn(out);
            // Event stays in the legacy unit (USDC raw per 1e18 token).
            emit BuybackExecuted(spent, out, twE36 / 1e18);
            return (spent, out);
        } catch {
            revert SlippageTooHigh();
        }
    }

    /// @dev Largest USDC input that still clears minOut. A zero USDC reserve means the pool
    /// has no constant-product depth model (test doubles); the caller's spend stands.
    /// quoteBuy is out = T·net/(U+net), net = in−floor(in·fee/BPS), and
    /// minOut = floor(in·(BPS−fee)·(BPS−slip)·1e36/(twE36·BPS·BPS)). Those meet when
    /// U + net ≤ T·twE36/((BPS−slip)·1e32). Fee is already on both sides, so it only
    /// grosses the input up: cap = floor((limit−U)·BPS/(BPS−fee))−1. The final −1 covers
    /// the remaining division dust. Spot above TWAP makes `limit` smaller; there is no
    /// separate premium term. Zero means nothing is fillable inside the slippage budget.
    /// The cap is sized on a budget CLIP_HEADROOM_BPS tighter than the one minOut enforces,
    /// so at the cap the modelled output clears minOut by ~1 bp of itself wherever spot sits
    /// in the budget. After migration the real fill is a V3 swap: fee rounded up, reserves
    /// from liquidity/sqrtPrice, tick math. It lands ~1e-8 under this model, and a cap with
    /// zero margin reverted every time. 1 bp is ≫ that error and ≪ the 100 bp budget.
    function _fillableBuyback(address pool, uint256 twE36, uint256 fee, uint256 slippage, uint256 wanted)
        private
        view
        returns (uint256)
    {
        (uint256 reserveUsdc, uint256 reserveToken) = ITokenPool(pool).reserves();
        if (reserveUsdc == 0) return wanted;
        if (reserveToken == 0 || slippage == 0 || slippage >= BPS || fee >= BPS) return 0;
        uint256 limit = Math.mulDiv(reserveToken, twE36, (BPS - slippage + CLIP_HEADROOM_BPS) * 1e32);
        if (limit <= reserveUsdc) return 0;
        uint256 gross = Math.mulDiv(limit - reserveUsdc, BPS, BPS - fee);
        if (gross == 0) return 0;
        return Math.min(wanted, gross - 1);
    }

    PlatformParams public queuedParams;
    uint64 public paramsAt;
    event PlatformParamsQueued(PlatformParams params, uint64 effectiveAt);
    event PlatformParamsApplied(PlatformParams params);
    modifier onlyDev() {
        if (msg.sender != registry.modules(perpMarket).dev) revert NotDev();
        _;
    }

    function _checkOwner() internal view override {
        if (msg.sender != owner()) revert NotOwner();
    }

    function isDue() external view returns (bool collectDue, bool dividendDue, bool buybackDue) {
        uint256 interval = uint256(autoIntervalHours) * 1 hours;
        return (
            block.timestamp >= lastCollectAt + interval,
            block.timestamp >= lastDividendAt + interval,
            block.timestamp >= lastBuybackAt + interval
        );
    }

    function setAutoInterval(uint8 hours_) external onlyDev {
        _validateInterval(hours_);
        autoIntervalHours = hours_;
        emit AutoIntervalSet(hours_);
    }

    function queuePlatformParams(PlatformParams calldata pp) external onlyOwner {
        _validateParams(pp);
        queuedParams = pp;
        paramsAt = uint64(block.timestamp + PARAM_DELAY);
        emit PlatformParamsQueued(pp, paramsAt);
    }

    function applyPlatformParams() external onlyOwner {
        if (paramsAt == 0) revert NothingQueued();
        if (block.timestamp < paramsAt) revert NotReady(paramsAt);
        platformParams = queuedParams;
        delete queuedParams;
        delete paramsAt;
        emit PlatformParamsApplied(platformParams);
    }

    function claimDev(address to) external onlyDev nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert ZeroAddress();
        amount = devClaimable;
        devClaimable = 0;
        if (amount != 0) usdc.safeTransfer(to, amount);
        emit DevClaimed(to, amount);
    }

    Split public queued;
    uint64 public queuedAt;

    function queueSplit(Split calldata s) external onlyDev {
        _validate(s, registry.modules(perpMarket).official);
        Split memory old = currentSplit;
        uint256 oldRest = BPS - PLATFORM_BPS - old.refBps;
        uint256 newRest = BPS - PLATFORM_BPS - s.refBps;
        // Per stream, on the post-referral remainder. Buyback cannot fill in for a smaller dividend.
        bool better = uint256(s.holdBps) * newRest >= uint256(old.holdBps) * oldRest
            && uint256(s.lpBps) * newRest >= uint256(old.lpBps) * oldRest && s.refBps <= old.refBps;
        if (better) {
            currentSplit = s;
            delete queued;
            delete queuedAt;
            emit SplitApplied(s);
        } else {
            queued = s;
            queuedAt = uint64(block.timestamp + SPLIT_DELAY);
            emit SplitQueued(s, queuedAt);
        }
    }

    function applySplit() external {
        if (queuedAt == 0) revert NothingQueued();
        if (block.timestamp < queuedAt) revert NotReady(queuedAt);
        _validate(queued, registry.modules(perpMarket).official);
        currentSplit = queued;
        delete queued;
        delete queuedAt;
        emit SplitApplied(currentSplit);
    }
}
