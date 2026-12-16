// SPDX-License-Identifier: GPL-2.0-or-later

pragma solidity ^0.8.0;

import "../../role/RoleModule.sol";
import "../../oracle/IOracleProvider.sol";
import "../../oracle/OracleUtils.sol";
import "../../chain/Chain.sol";
import "./lazer/IPythLazer.sol";
import "./lazer/PythLazerLib.sol";
import "./lazer/PythLazerStructs.sol";

// @title PythLazerProvider
// @dev Perpetual exchange core oracle provider backed by Pyth Pro (Lazer).
// The keeper fetches a signed `evm` update from the Lazer API and passes it as the per-token `data`.
// This provider has the PythLazer contract verify the signature, parses the payload and prices the token.
// Relayers may also submit signed updates ahead of time. Empty `data` explicitly reads
// the verified cache; nonempty `data` verifies that update directly, without falling back.
//
// min = best bid, max = best ask: the perpetual exchange core picks max for opening longs / closing shorts and min for the opposite.
// The update must carry the properties bestBidPrice, bestAskPrice and exponent for the configured feed. A feed without a
// book (an index such as the 24/7 gold price) is quoted at its price +/- maxSpreadBps / 2.
//
// The returned timestamp is the update's own timestamp, so an order can only be filled by an update
// produced after the order was created (enforced by the Oracle's timestamp checks).
//
// Controlled direct reads pay verification fees from this contract's balance.
// Public cache updates must carry their exact verification fee and cannot spend those reserves.
// PythLazerLib is an external library: link it when deploying.
contract PythLazerProvider is RoleModule, IOracleProvider {
    struct TokenConfig {
        bool enabled;
        // fixed price per smallest token unit, 30-decimal exchange core format; 0 = read Lazer (used for stable collateral)
        uint256 fixedPrice;
        // Pyth Pro price feed id, e.g. BTC/USD = 1
        uint32 feedId;
        // decimals the perpetual exchange core uses for the token
        uint8 tokenDecimals;
        // reject the price when (ask - bid) / bid exceeds this, in basis points
        uint16 maxSpreadBps;
        // reject the update when it is older than this many seconds
        uint32 maxAgeSeconds;
    }

    struct CachedPrice {
        uint256 min;
        uint256 max;
        uint64 publishTimeMicros;
    }

    IPythLazer public immutable lazer;

    mapping(address => TokenConfig) public tokenConfigs;
    mapping(address => CachedPrice) private cachedPrices;
    /// @notice True only for bookless index feeds (e.g. Metal.Index.GOLD/USD 24/7). Standard assets MUST carry both
    /// `bestBidPrice` and `bestAskPrice` so callers cannot omit BBO to fabricate `±maxSpreadBps/2` spreads or bypass
    /// `LazerSpreadTooWide`.
    mapping(address => bool) public isIndexFeed;
    // Trading session gate per index token: 0 = 24x7 unrestricted, 1 = US Equity 23x5 session
    // (Sun 21:00 - Fri 20:00 America/New_York with daily 20:00-21:00 ET clearing pause), 2 = RWA 24x5 session (Sun 17:00 - Fri 17:00 America/New_York).
    // Blocks carried-forward closing prices on Pyth Lazer fixed_rate 200ms during weekend/holiday/maintenance closures.
    mapping(address => uint8) public sessionGroup;

    uint8 public constant SESSION_ALWAYS_OPEN = 0;
    uint8 public constant SESSION_US_EQUITY = 1;
    uint8 public constant SESSION_RWA_24X5 = 2;
    uint16 public constant MAX_SPREAD_BPS = 2_000;
    /// @notice Upper bounds for Pyth confidence-interval dynamic spread widening.
    uint16 public constant MAX_CONF_THRESHOLD_BPS = 500;
    uint16 public constant MAX_CONF_MULTIPLIER_BPS = 50_000; // 5.0x
    uint16 public constant MAX_CONF_EXPANSION_BPS = 500; // +/-5% per side cap

    /// @notice Deadband threshold (bps of price) below which Pyth `confidence` does not widen [min, max].
    /// Default 10 bps (0.10%): calm BTC/ETH (~5-6 bps conf) keeps raw Pyth BBO with zero extra friction.
    uint16 public confThresholdBps = 10;
    /// @notice Multiplier (10_000 = 1.0x) applied to `(confidence - deadband)` when expanding [min, max]; 0 disables.
    uint16 public confMultiplierBps = 10_000;

    event TokenConfigSet(address indexed token, TokenConfig config);
    event IndexFeedSet(address indexed token, bool indexOnly);
    event SessionGroupSet(address indexed token, uint8 group);
    event ConfSpreadParamsSet(uint16 thresholdBps, uint16 multiplierBps);
    event PriceUpdated(address indexed token, uint256 min, uint256 max, uint64 publishTimeMicros);

    error LazerInvalidChannel(address token);
    error LazerTokenNotConfigured(address token);
    error LazerPriceNotUpdated(address token);
    error LazerFutureUpdate(address token, uint256 updateTimestamp);
    error LazerNonIncreasingUpdate(address token, uint64 previous, uint64 received);
    error LazerInvalidTokenConfig(address token);
    error LazerInvalidSessionGroup(uint8 group);
    error LazerInvalidConfSpreadParams(uint16 thresholdBps, uint16 multiplierBps);
    error LazerMarketClosed(address token, uint256 timestamp, uint8 sessionGroup);
    error LazerMissingProperty(address token, uint8 property);
    error LazerNotRoleAdmin(address caller);
    error LazerFeedNotInUpdate(address token, uint32 feedId);
    error LazerMissingBookPrice(address token);
    error LazerInvalidPrice(address token, int64 bid, int64 ask);
    error LazerInvalidExponent(address token, int16 expo);
    error LazerSpreadTooWide(address token, int64 bid, int64 ask, uint16 maxSpreadBps);
    error LazerStaleUpdate(address token, uint256 updateTimestamp, uint256 maxAgeSeconds);
    error LazerInsufficientFee(uint256 required, uint256 balance);
    error LazerInvalidVerificationFee(uint256 required, uint256 received);
    error LazerWithdrawFailed();

    constructor(RoleStore _roleStore, IPythLazer _lazer) RoleModule(_roleStore) {
        lazer = _lazer;
    }

    receive() external payable {}

    function shouldAdjustTimestamp() external pure returns (bool) {
        return false;
    }

    function isChainlinkOnChainProvider() external pure returns (bool) {
        return false;
    }

    // A feed id, precision or fixed price decides every price this token gets, so changing one (or enabling
    // a token) is ROLE_ADMIN (on mainnet the timelock); CONFIG_KEEPER keeps the policy knobs (spread, age, disabling).
    // A fixed price is for USD stablecoins only: it must sit within 2% of 1 USD per whole token.
    uint256 public constant FIXED_PRICE_MAX_DEVIATION_BPS = 200;

    function setTokenConfig(address token, TokenConfig calldata config) external onlyConfigKeeper {
        TokenConfig memory old = tokenConfigs[token];
        if (
            (config.fixedPrice != old.fixedPrice || config.feedId != old.feedId ||
                config.tokenDecimals != old.tokenDecimals || (config.enabled && !old.enabled)) &&
            !roleStore.hasRole(msg.sender, Role.ROLE_ADMIN)
        ) {
            revert LazerNotRoleAdmin(msg.sender);
        }
        if (config.fixedPrice != 0) {
            if (config.tokenDecimals > 30) revert LazerInvalidTokenConfig(token);
            uint256 oneUsd = 10 ** (30 - uint256(config.tokenDecimals));
            uint256 diff = config.fixedPrice > oneUsd ? config.fixedPrice - oneUsd : oneUsd - config.fixedPrice;
            if (diff * 10_000 > oneUsd * FIXED_PRICE_MAX_DEVIATION_BPS) revert LazerInvalidTokenConfig(token);
        }
        if (config.enabled && config.fixedPrice == 0) {
            if (
                config.feedId == 0 || config.tokenDecimals > 30 || config.maxSpreadBps == 0
                    || config.maxSpreadBps > MAX_SPREAD_BPS || config.maxAgeSeconds == 0
            ) {
                revert LazerInvalidTokenConfig(token);
            }
        }
        // Cached values must never survive a feed, precision or policy change.
        delete cachedPrices[token];
        tokenConfigs[token] = config;
        emit TokenConfigSet(token, config);
    }

    function setIndexFeed(address token, bool indexOnly) external {
        if (!roleStore.hasRole(msg.sender, Role.ROLE_ADMIN)) revert LazerNotRoleAdmin(msg.sender);
        delete cachedPrices[token];
        isIndexFeed[token] = indexOnly;
        emit IndexFeedSet(token, indexOnly);
    }

    function setSessionGroup(address token, uint8 group) external onlyConfigKeeper {
        if (group > SESSION_RWA_24X5) revert LazerInvalidSessionGroup(group);
        uint8 old = sessionGroup[token];
        // Tightening a 24x7 feed into a restricted RWA session is allowed for CONFIG_KEEPER; loosening or switching
        // an already-restricted RWA session requires ROLE_ADMIN (Timelock on mainnet).
        if (old != SESSION_ALWAYS_OPEN && group != old && !roleStore.hasRole(msg.sender, Role.ROLE_ADMIN)) {
            revert LazerNotRoleAdmin(msg.sender);
        }
        delete cachedPrices[token];
        sessionGroup[token] = group;
        emit SessionGroupSet(token, group);
    }

    /// @notice Configures Pyth confidence-interval dynamic spread widening (CONFIG_KEEPER).
    /// Set `multiplierBps = 0` to disable confidence widening (and stop requiring the Confidence property).
    function setConfSpreadParams(uint16 thresholdBps, uint16 multiplierBps) external onlyConfigKeeper {
        if (thresholdBps > MAX_CONF_THRESHOLD_BPS || multiplierBps > MAX_CONF_MULTIPLIER_BPS) {
            revert LazerInvalidConfSpreadParams(thresholdBps, multiplierBps);
        }
        confThresholdBps = thresholdBps;
        confMultiplierBps = multiplierBps;
        emit ConfSpreadParamsSet(thresholdBps, multiplierBps);
    }

    // recover the native token kept for verification fees
    function withdraw(address payable to, uint256 amount) external onlyConfigKeeper {
        (bool ok, ) = to.call{value: amount}("");
        if (!ok) {
            revert LazerWithdrawFailed();
        }
    }

    function getOraclePrice(
        address token,
        bytes memory data
    ) external onlyController returns (OracleUtils.ValidatedPrice memory) {
        TokenConfig memory c = tokenConfigs[token];
        if (!c.enabled) {
            revert LazerTokenNotConfigured(token);
        }

        if (c.fixedPrice != 0) {
            return OracleUtils.ValidatedPrice({
                token: token,
                min: c.fixedPrice,
                max: c.fixedPrice,
                timestamp: Chain.currentTimestamp(),
                provider: address(this)
            });
        }

        if (data.length == 0) {
            (uint256 min, uint256 max, uint256 updatedAt) = getPrice(token);
            return OracleUtils.ValidatedPrice(token, min, max, updatedAt, address(this));
        }
        // The keeper execution path takes the same fixed_rate@200ms channel as updatePrice, the
        // sequencer and OpenLiquidator, so a keeper cannot pick the best of many real-time updates in the age window
        PythLazerStructs.Update memory update = _verify(data);
        if (update.channel != PythLazerStructs.Channel.FixedRate200) revert LazerInvalidChannel(token);
        return _priceFromUpdate(token, c, update);
    }

    /// @notice Reads verified on-chain bid/ask prices in exchange core units and their real publication time.
    function getPrice(address token) public view returns (uint256 min, uint256 max, uint256 updatedAt) {
        TokenConfig memory c = tokenConfigs[token];
        if (!c.enabled) revert LazerTokenNotConfigured(token);
        if (c.fixedPrice != 0) return (c.fixedPrice, c.fixedPrice, Chain.currentTimestamp());
        CachedPrice memory price = cachedPrices[token];
        if (price.publishTimeMicros == 0) revert LazerPriceNotUpdated(token);
        updatedAt = uint256(price.publishTimeMicros) / 1e6;
        _validateTimestamp(token, updatedAt, c.maxAgeSeconds);
        _validateSession(token, sessionGroup[token], Chain.currentTimestamp());
        return (price.min, price.max, updatedAt);
    }

    /// @notice Any relayer may submit a signed update and must pay its exact verification fee.
    function updatePrice(address token, bytes calldata data) external payable {
        TokenConfig memory c = tokenConfigs[token];
        if (!c.enabled || c.fixedPrice != 0) revert LazerInvalidTokenConfig(token);
        uint256 fee = lazer.verification_fee();
        if (msg.value != fee) revert LazerInvalidVerificationFee(fee, msg.value);
        PythLazerStructs.Update memory update = _verify(data);
        // fixed_rate@200ms only, as the sequencer and OpenLiquidator: on the real-time channel a relayer could pick
        // the most favourable of many signed updates for the cached price
        if (update.channel != PythLazerStructs.Channel.FixedRate200) revert LazerInvalidChannel(token);
        OracleUtils.ValidatedPrice memory price = _priceFromUpdate(token, c, update);
        uint64 previous = cachedPrices[token].publishTimeMicros;
        if (update.timestamp <= previous) revert LazerNonIncreasingUpdate(token, previous, update.timestamp);
        cachedPrices[token] = CachedPrice(price.min, price.max, update.timestamp);
        emit PriceUpdated(token, price.min, price.max, update.timestamp);
    }

    function _validateTimestamp(address token, uint256 updatedAt, uint32 maxAgeSeconds) private view {
        if (updatedAt > Chain.currentTimestamp()) revert LazerFutureUpdate(token, updatedAt);
        if (Chain.currentTimestamp() - updatedAt > maxAgeSeconds) {
            revert LazerStaleUpdate(token, updatedAt, maxAgeSeconds);
        }
    }

    function _priceFromUpdate(address token, TokenConfig memory c, PythLazerStructs.Update memory update)
        private
        view
        returns (OracleUtils.ValidatedPrice memory)
    {
        PythLazerStructs.Feed memory feed = _findFeed(token, update, c.feedId);

        // the update timestamp is in microseconds
        uint256 updatedAt = uint256(update.timestamp) / 1e6;
        _validateTimestamp(token, updatedAt, c.maxAgeSeconds);
        _validateFeedSession(token, c.maxAgeSeconds, updatedAt, feed);

        int64 bid;
        int64 ask;
        bool hasBid = PythLazerLib.hasBestBidPrice(feed);
        bool hasAsk = PythLazerLib.hasBestAskPrice(feed);
        // Non-index feeds MUST carry both bestBidPrice and bestAskPrice; index feeds may fall back to `price` only
        // when neither book side is present.
        if (!isIndexFeed[token]) {
            if (!hasBid || !hasAsk) revert LazerMissingBookPrice(token);
        }
        if (hasBid || hasAsk) {
            if (!hasBid || !hasAsk) revert LazerMissingBookPrice(token);
            bid = PythLazerLib.getBestBidPrice(feed);
            ask = PythLazerLib.getBestAskPrice(feed);
            if (bid <= 0 || ask < bid) {
                revert LazerInvalidPrice(token, bid, ask);
            }
            if (uint256(uint64(ask - bid)) * 10000 > uint256(uint64(bid)) * c.maxSpreadBps) {
                revert LazerSpreadTooWide(token, bid, ask, c.maxSpreadBps);
            }
        } else {
            // Index feeds (e.g. Metal.Index.GOLD/USD, 24/7) publish a price without a book.
            // Quote it with half of maxSpreadBps on each side.
            int64 price = PythLazerLib.getPrice(feed);
            if (price <= 0) revert LazerInvalidPrice(token, price, price);
            int64 half = int64(int256((uint256(uint64(price)) * c.maxSpreadBps) / 20000));
            bid = price - half;
            ask = price + half;
            if (bid <= 0 || ask < bid) revert LazerInvalidPrice(token, bid, ask);
        }

        // Dynamic flash-crash / depeg shield: expand [bid, ask] using Pyth `confidence` beyond `confThresholdBps`.
        (bid, ask) = _applyConfidenceSpread(token, feed, bid, ask);

        int16 expo = PythLazerLib.getExponent(feed);
        uint256 scaledMin = _scale(token, uint256(uint64(bid)), expo, c.tokenDecimals);
        uint256 scaledMax = _scale(token, uint256(uint64(ask)), expo, c.tokenDecimals);
        if (scaledMin == 0 || scaledMax < scaledMin) revert LazerInvalidPrice(token, bid, ask);
        return OracleUtils.ValidatedPrice({
            token: token,
            min: scaledMin,
            max: scaledMax,
            timestamp: updatedAt,
            provider: address(this)
        });
    }

    function _applyConfidenceSpread(
        address token,
        PythLazerStructs.Feed memory feed,
        int64 bid,
        int64 ask
    ) private view returns (int64, int64) {
        uint16 multBps = confMultiplierBps;
        if (multBps == 0) return (bid, ask);
        if (!PythLazerLib.isConfidenceRequested(feed)) {
            revert LazerMissingProperty(token, uint8(PythLazerStructs.PriceFeedProperty.Confidence));
        }
        if (!PythLazerLib.hasConfidence(feed)) {
            return (bid, ask);
        }
        uint256 conf = uint256(PythLazerLib.getConfidence(feed));
        uint256 center = (uint256(uint64(bid)) + uint256(uint64(ask))) / 2;
        if (PythLazerLib.hasPrice(feed)) {
            int64 p = PythLazerLib.getPrice(feed);
            if (p > 0) center = uint256(uint64(p));
        }
        uint256 deadband = (center * uint256(confThresholdBps)) / 10_000;
        if (conf <= deadband) return (bid, ask);
        uint256 extra = ((conf - deadband) * uint256(multBps)) / 10_000;
        uint256 maxExtra = (center * uint256(MAX_CONF_EXPANSION_BPS)) / 10_000;
        if (extra > maxExtra) extra = maxExtra;
        uint256 confBid = center > extra ? center - extra : 1;
        uint256 confAsk = center + extra;
        if (confBid < uint256(uint64(bid))) {
            bid = int64(int256(confBid));
        }
        if (confAsk > uint256(uint64(ask)) && confAsk <= uint256(uint64(type(int64).max))) {
            ask = int64(int256(confAsk));
        }
        return (bid, ask);
    }

    // signature + trusted signer check by PythLazer, then parse the payload
    function _verify(bytes memory data) internal returns (PythLazerStructs.Update memory) {
        uint256 fee = lazer.verification_fee();
        if (fee > address(this).balance) {
            revert LazerInsufficientFee(fee, address(this).balance);
        }
        (bytes memory payload, ) = lazer.verifyUpdate{value: fee}(data);
        return PythLazerLib.parseUpdateFromPayload(payload);
    }

    function _findFeed(
        address token,
        PythLazerStructs.Update memory update,
        uint32 feedId
    ) internal pure returns (PythLazerStructs.Feed memory) {
        for (uint256 i; i < update.feeds.length; i++) {
            if (PythLazerLib.getFeedId(update.feeds[i]) == feedId) {
                return update.feeds[i];
            }
        }
        revert LazerFeedNotInUpdate(token, feedId);
    }

    // Lazer value = raw * 10^expo USD; exchange core value = USD * 10^(30 - tokenDecimals) per smallest token unit
    function _scale(address token, uint256 raw, int16 expo, uint8 tokenDecimals) internal pure returns (uint256) {
        int256 exp = int256(30) - int256(uint256(tokenDecimals)) + int256(expo);
        if (exp < -77 || exp > 77) revert LazerInvalidExponent(token, expo);
        if (exp >= 0) {
            return raw * 10 ** uint256(exp);
        }
        return raw / 10 ** uint256(-exp);
    }

    function _validateFeedSession(
        address token,
        uint32 maxAgeSeconds,
        uint256 updatedAt,
        PythLazerStructs.Feed memory feed
    ) private view {
        uint8 group = sessionGroup[token];
        _validateSession(token, group, updatedAt);
        if (!PythLazerLib.isFeedUpdateTimestampRequested(feed)) {
            revert LazerMissingProperty(token, uint8(PythLazerStructs.PriceFeedProperty.FeedUpdateTimestamp));
        }
        if (PythLazerLib.hasFeedUpdateTimestamp(feed)) {
            _validateTimestamp(token, uint256(PythLazerLib.getFeedUpdateTimestamp(feed)) / 1e6, maxAgeSeconds);
        } else if (!isIndexFeed[token]) {
            revert LazerMissingProperty(token, uint8(PythLazerStructs.PriceFeedProperty.FeedUpdateTimestamp));
        }
        if (group != SESSION_ALWAYS_OPEN) {
            if (!PythLazerLib.hasMarketSession(feed)) {
                revert LazerMissingProperty(token, uint8(PythLazerStructs.PriceFeedProperty.MarketSession));
            }
            PythLazerStructs.MarketSession ms = PythLazerLib.getMarketSession(feed);
            if (ms == PythLazerStructs.MarketSession.Closed) {
                revert LazerMarketClosed(token, updatedAt, group);
            }
        }
    }

    function _validateSession(address token, uint8 group, uint256 unixSec) private pure {
        if (group != SESSION_ALWAYS_OPEN && !isSessionOpen(group, unixSec)) {
            revert LazerMarketClosed(token, unixSec, group);
        }
    }

    /// @notice Deterministic America/New_York (EST UTC-5 / EDT UTC-4) trading-hours check, including NYSE full-day
    /// holidays, NYSE 13:00 ET early-close sessions, and global FX/Metals Jan 1 & Dec 25 holiday closures.
    function isSessionOpen(uint8 group, uint256 unixSec) public pure returns (bool) {
        if (group == SESSION_ALWAYS_OPEN) return true;
        if (unixSec < 5 hours) return false;
        bool dst = _isUsDstUtc(unixSec);
        uint256 nySec = unixSec - (dst ? 4 hours : 5 hours);
        uint256 nyDays = nySec / 86400;
        uint256 nyDow = (nyDays + 4) % 7; // 0 = Sun, 1 = Mon .. 5 = Fri, 6 = Sat
        uint256 nyMin = (nySec % 86400) / 60;
        (uint256 year, uint256 month, uint256 day) = _civilFromDays(nyDays);
        if (group == SESSION_US_EQUITY) {
            if (nyDow == 6) return false;
            if (nyDow == 0) {
                if (nyMin < 21 * 60) return false;
                (uint256 nY, uint256 nM, uint256 nD) = _civilFromDays(nyDays + 1);
                return !_isUsEquityHoliday(nY, nM, nD, 1);
            }
            if (nyMin >= 21 * 60) {
                if (nyDow == 5) return false;
                (uint256 nY, uint256 nM, uint256 nD) = _civilFromDays(nyDays + 1);
                return !_isUsEquityHoliday(nY, nM, nD, nyDow + 1);
            }
            if (_isUsEquityHoliday(year, month, day, nyDow)) return false;
            uint256 closeMin = _isUsEquityEarlyClose(month, day, nyDow) ? 17 * 60 : 20 * 60;
            return nyMin < closeMin;
        }
        if (group == SESSION_RWA_24X5) {
            if (nyDow == 6) return false;
            if ((month == 12 && day == 25) || (month == 1 && day == 1)) return false;
            if (nyDow == 0) return nyMin >= 17 * 60;
            if (nyDow == 5) return nyMin < 17 * 60;
            return true;
        }
        return false;
    }

    function _civilFromDays(uint256 unixDays) private pure returns (uint256 year, uint256 month, uint256 day) {
        uint256 z = unixDays + 719468;
        uint256 era = z / 146097;
        uint256 doe = z - era * 146097;
        uint256 yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        year = yoe + era * 400;
        uint256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        uint256 mp = (5 * doy + 2) / 153;
        day = doy - (153 * mp + 2) / 5 + 1;
        month = mp < 10 ? mp + 3 : mp - 9;
        if (month <= 2) year += 1;
    }

    function _matchesObservedFixed(uint256 month, uint256 day, uint256 dow, uint256 targetMonth, uint256 targetDay)
        private
        pure
        returns (bool)
    {
        if (month == targetMonth && day == targetDay && dow >= 1 && dow <= 5) return true;
        if (month == targetMonth && day + 1 == targetDay && dow == 5) return true;
        if (month == targetMonth && day == targetDay + 1 && dow == 1) return true;
        return false;
    }

    function _isUsEquityHoliday(uint256 year, uint256 month, uint256 day, uint256 dow) private pure returns (bool) {
        if (_matchesObservedFixed(month, day, dow, 1, 1)) return true; // New Year's Day (NYSE Rule 7.2: no Friday Dec 31 closure when Jan 1 is Saturday)
        if (year >= 2022 && _matchesObservedFixed(month, day, dow, 6, 19)) return true; // Juneteenth
        if (_matchesObservedFixed(month, day, dow, 7, 4)) return true; // Independence Day
        if (_matchesObservedFixed(month, day, dow, 12, 25)) return true; // Christmas Day
        if (month == 1 && dow == 1 && day >= 15 && day <= 21) return true; // MLK Jr. Day
        if (month == 2 && dow == 1 && day >= 15 && day <= 21) return true; // Presidents' Day
        if (month == 5 && dow == 1 && day >= 25 && day <= 31) return true; // Memorial Day
        if (month == 9 && dow == 1 && day >= 1 && day <= 7) return true; // Labor Day
        if (month == 11 && dow == 4 && day >= 22 && day <= 28) return true; // Thanksgiving
        // Good Friday (2 days before Meeus Gregorian Easter Sunday; always March or April, never crosses month < March 20)
        if (month == 3 || month == 4) {
            (uint256 eMonth, uint256 eDay) = _easterSunday(year);
            if (eDay > 2) {
                if (month == eMonth && day == eDay - 2) return true;
            } else {
                // Easter on April 1 -> Good Friday March 30; Easter on April 2 -> Good Friday March 31
                if (eMonth == 4 && month == 3 && day == 29 + eDay) return true;
            }
        }
        return false;
    }

    function _isUsEquityEarlyClose(uint256 month, uint256 day, uint256 dow) private pure returns (bool) {
        if (month == 11 && dow == 5 && day >= 23 && day <= 29) return true; // Day after Thanksgiving (Black Friday)
        if (month == 7 && day == 3 && dow >= 1 && dow <= 4) return true; // July 3rd (Mon-Thu)
        if (month == 12 && day == 24 && dow >= 1 && dow <= 4) return true; // Christmas Eve (Mon-Thu)
        return false;
    }

    function _easterSunday(uint256 year) private pure returns (uint256 month, uint256 day) {
        uint256 a = year % 19;
        uint256 b = year / 100;
        uint256 c = year % 100;
        uint256 d = b / 4;
        uint256 e = b % 4;
        uint256 f = (b + 8) / 25;
        uint256 g = (b - f + 1) / 3;
        uint256 h = (19 * a + b + 30 - d - g + 15) % 30;
        uint256 i = c / 4;
        uint256 k = c % 4;
        uint256 l = (32 + 2 * e + 2 * i + 70 - h - k) % 7;
        uint256 m = (a + 11 * h + 22 * l) / 451;
        uint256 n = h + l + 114 - 7 * m;
        month = n / 31;
        day = (n % 31) + 1;
    }

    // US DST (2nd Sunday of March 07:00 UTC -> 1st Sunday of November 06:00 UTC) via Hinnant civil-from-days.
    function _isUsDstUtc(uint256 unixSec) private pure returns (bool) {
        uint256 unixDays = unixSec / 86400;
        (, uint256 month, uint256 day) = _civilFromDays(unixDays);
        if (month < 3 || month > 11) return false;
        if (month > 3 && month < 11) return true;
        uint256 dow = (unixDays + 4) % 7;
        uint256 secOfDay = unixSec % 86400;
        if (month == 3) {
            if (day < dow + 8) return false;
            if (dow == 0 && day <= 14) return secOfDay >= 7 * 3600;
            return true;
        }
        if (day < dow + 1) return true;
        if (dow == 0 && day <= 7) return secOfDay < 6 * 3600;
        return false;
    }
}
