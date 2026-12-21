// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPancakeV2Pair} from "../interfaces/IPancakeV2.sol";
import {IPancakeV3Pool} from "../interfaces/IPancakeV3.sol";
import {ProjectRegistry} from "../revenue/ProjectRegistry.sol";
import {TickMathV3} from "./TickMathV3.sol";

/// @notice Per-project quote-per-meme TWAP over official Pancake V2 pair cumulative prices.
contract MemeTwapOracle {
    error Invalid();
    error NotMigrated();
    error TooEarly();
    error NoHistory();
    error ZeroPrice();

    // A full 24h at five-minute spacing requires both endpoints of all 288 intervals.
    uint16 public constant CAP = 289;
    uint64 public constant MIN_INTERVAL = 300;
    uint256 private constant Q112 = 1 << 112;

    struct Observation {
        uint64 timestamp;
        int56 tickCumulative;
        uint256 cumulativeQ112;
        uint256 cumulativeE36;
    }

    ProjectRegistry public immutable registry;
    mapping(address => Observation[CAP]) private observations;
    mapping(address => uint16) private nextIndex;
    mapping(address => uint16) private count;

    event Recorded(address indexed project, uint64 timestamp, uint256 cumulativeE36);

    constructor(ProjectRegistry r) {
        if (address(r).code.length == 0) revert Invalid();
        registry = r;
    }

    function pairOf(address project) public view returns (address pair) {
        (bytes32 poolRef,) = registry.poolOf(project);
        pair = address(uint160(uint256(poolRef)));
    }

    function _isV3(address project) private view returns (bool) {
        return registry.poolKindOf(project) == ProjectRegistry.PoolKind.V3;
    }

    /// @dev Converts Pancake V3 sqrtPriceX96 to quote-per-meme scaled by 1e36 without uint256 overflow.
    function _sqrtPriceX96ToE36(uint160 sqrtPriceX96, bool memeIs0) internal pure returns (uint256 priceE36) {
        if (sqrtPriceX96 == 0) revert ZeroPrice();
        if (memeIs0) {
            uint256 num = Math.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), 1 << 64);
            priceE36 = Math.mulDiv(num, 1e36, 1 << 128);
        } else if (sqrtPriceX96 <= type(uint128).max) {
            uint256 denom = uint256(sqrtPriceX96) * uint256(sqrtPriceX96);
            priceE36 = Math.mulDiv(1 << 192, 1e36, denom);
        } else {
            uint256 denom = Math.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), 1 << 64);
            priceE36 = Math.mulDiv(1 << 128, 1e36, denom);
        }
        if (priceE36 == 0) revert ZeroPrice();
    }

    function _spot(address project, address pair) public view returns (uint256 priceE36) {
        if (_isV3(project)) {
            IPancakeV3Pool p = IPancakeV3Pool(pair);
            (uint160 sqrtPriceX96,,,,,,) = p.slot0();
            return _sqrtPriceX96ToE36(sqrtPriceX96, p.token0() == project);
        }
        (uint112 r0, uint112 r1,) = IPancakeV2Pair(pair).getReserves();
        (uint256 memeReserve, uint256 quoteReserve) =
            IPancakeV2Pair(pair).token0() == project ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        if (memeReserve == 0 || quoteReserve == 0) revert ZeroPrice();
        priceE36 = Math.mulDiv(quoteReserve, 1e36, memeReserve);
    }

    function _tickDeltaToE36(address project, address pool, int56 delta, uint256 elapsed)
        private
        view
        returns (uint256 priceE36)
    {
        if (elapsed == 0 || elapsed > uint256(uint56(type(int56).max))) revert Invalid();
        int56 win = int56(uint56(elapsed));
        int24 avgTick = int24(delta / win);
        if (delta < 0 && (delta % win != 0)) {
            avgTick -= 1;
        }
        uint160 sqrtPriceX96 = TickMathV3.getSqrtRatioAtTick(avgTick);
        return _sqrtPriceX96ToE36(sqrtPriceX96, IPancakeV3Pool(pool).token0() == project);
    }

    /// @dev Flash-loan-resistant Pancake V3 tickCumulative as of `block.timestamp`.
    /// `observe([0])` only accumulates prior-block ticks (same-block swaps have zero weight)
    /// and never reverts with "OLD" regardless of the pool's native observation cardinality.
    function _v3CurrentTickCumulative(address pool) private view returns (int56 tickCumulative) {
        uint32[] memory secondsAgos = new uint32[](1);
        secondsAgos[0] = 0;
        (int56[] memory tickCumulatives,) = IPancakeV3Pool(pool).observe(secondsAgos);
        if (tickCumulatives.length == 0) revert NoHistory();
        return tickCumulatives[0];
    }

    function _v3TwapE36(address project, address pool, uint32 window) private view returns (bool ok, uint256 priceE36) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        secondsAgos[1] = 0;
        try IPancakeV3Pool(pool).observe(secondsAgos) returns (int56[] memory tickCumulatives, uint160[] memory) {
            if (tickCumulatives.length < 2) return (false, 0);
            int56 delta;
            unchecked {
                delta = tickCumulatives[1] - tickCumulatives[0];
            }
            return (true, _tickDeltaToE36(project, pool, delta, window));
        } catch {
            return (false, 0);
        }
    }

    /// @dev Counterfactual Pancake V2 UQ112x112 quote-per-meme cumulative price as of `block.timestamp`.
    /// Intra-block trades update `priceXCumulativeLast` with prior-block reserves and set `blockTimestampLast`
    /// to `uint32(block.timestamp)`, so same-block flash-loan reserve manipulation receives zero time weight.
    function _currentCumulativeQ112(address project, address pair) private view returns (uint256 cumulativeQ112) {
        IPancakeV2Pair p = IPancakeV2Pair(pair);
        bool memeIs0 = p.token0() == project;
        (uint112 r0, uint112 r1, uint32 last) = p.getReserves();
        if (r0 == 0 || r1 == 0) revert ZeroPrice();
        cumulativeQ112 = memeIs0 ? p.price0CumulativeLast() : p.price1CumulativeLast();
        uint32 nowTs32 = uint32(block.timestamp);
        if (last != nowTs32) {
            unchecked {
                uint256 priceQ112 = memeIs0 ? (uint256(r1) * Q112) / r0 : (uint256(r0) * Q112) / r1;
                cumulativeQ112 += priceQ112 * (nowTs32 - last);
            }
        }
    }

    function spotE36(address project) external view returns (uint256) {
        address pair = pairOf(project);
        if (pair == address(0) || pair.code.length == 0) revert NotMigrated();
        return _spot(project, pair);
    }

    function observationCount(address project) external view returns (uint256) {
        return count[project];
    }

    function latest(address project) public view returns (uint64 timestamp, uint256 cumulativeE36) {
        uint16 n = count[project];
        if (n == 0) return (0, 0);
        uint16 i = nextIndex[project];
        Observation storage o = observations[project][i == 0 ? CAP - 1 : i - 1];
        return (o.timestamp, o.cumulativeE36);
    }

    /// @notice Seeds the initial graduation observation right after the official Pancake V2 pair is minted.
    function seed(address project, address pair) external returns (uint64 timestamp, uint256 cumulativeE36) {
        if (count[project] != 0) return latest(project);
        if (project == address(0) || pair == address(0) || pair.code.length == 0) revert NotMigrated();
        address bound = pairOf(project);
        if (bound != pair) {
            (bool ok, bytes memory data) = project.staticcall(abi.encodeWithSignature("migrator()"));
            if (!ok || data.length != 32 || abi.decode(data, (address)) != msg.sender) revert Invalid();
        }
        return _recordPair(project, pair);
    }

    /// @notice Permissionless sample. Returns the latest sample unchanged when called within MIN_INTERVAL.
    function record(address project) external returns (uint64 timestamp, uint256 cumulativeE36) {
        address pair = pairOf(project);
        if (pair == address(0) || pair.code.length == 0) revert NotMigrated();
        return _recordPair(project, pair);
    }

    function _recordPair(address project, address pair) private returns (uint64 timestamp, uint256 cumulativeE36) {
        timestamp = uint64(block.timestamp);
        uint16 n = count[project];
        uint16 write = nextIndex[project];
        if (_isV3(project)) {
            int56 curTickCum = _v3CurrentTickCumulative(pair);
            if (n != 0) {
                Observation storage prev = observations[project][write == 0 ? CAP - 1 : write - 1];
                if (timestamp < prev.timestamp) revert Invalid();
                if (uint256(timestamp) - prev.timestamp < MIN_INTERVAL) {
                    return (prev.timestamp, prev.cumulativeE36);
                }
                uint256 elapsed = uint256(timestamp) - prev.timestamp;
                int56 delta;
                unchecked {
                    delta = curTickCum - prev.tickCumulative;
                }
                uint256 avgPriceE36 = _tickDeltaToE36(project, pair, delta, elapsed);
                unchecked {
                    cumulativeE36 = prev.cumulativeE36 + avgPriceE36 * elapsed;
                }
            }
            observations[project][write] = Observation(timestamp, curTickCum, 0, cumulativeE36);
            nextIndex[project] = (write + 1) % CAP;
            if (n < CAP) count[project] = n + 1;
            emit Recorded(project, timestamp, cumulativeE36);
            return (timestamp, cumulativeE36);
        }
        uint256 cumQ112V2 = _currentCumulativeQ112(project, pair);
        if (n != 0) {
            Observation storage prev = observations[project][write == 0 ? CAP - 1 : write - 1];
            if (timestamp < prev.timestamp) revert Invalid();
            if (uint256(timestamp) - prev.timestamp < MIN_INTERVAL) {
                return (prev.timestamp, prev.cumulativeE36);
            }
            uint256 deltaQ112;
            unchecked {
                deltaQ112 = cumQ112V2 - prev.cumulativeQ112;
            }
            cumulativeE36 = prev.cumulativeE36 + Math.mulDiv(deltaQ112, 1e36, Q112);
        }
        observations[project][write] = Observation(timestamp, 0, cumQ112V2, cumulativeE36);
        nextIndex[project] = (write + 1) % CAP;
        if (n < CAP) count[project] = n + 1;
        emit Recorded(project, timestamp, cumulativeE36);
    }

    /// @notice Time-weighted quote-per-meme price scaled by 1e36 over `window` seconds.
    /// Uses Pancake V2's cumulative price integral since the newest stored sample at or before `now - window`
    /// (or the oldest stored sample when history is shorter than `window`).
    function twapE36(address project, uint32 window) public view returns (uint256 priceE36) {
        return _twapView(project, window, false);
    }

    /// @notice Same, but reverts NoHistory unless the samples cover the whole window.
    /// Used by minimum-output guards and the 24-hour mining cap leg.
    function twapE36Covered(address project, uint32 window) external view returns (uint256 priceE36) {
        return _twapView(project, window, true);
    }

    function _twapView(address project, uint32 window, bool requireCoverage) private view returns (uint256 priceE36) {
        if (window == 0) revert Invalid();
        address pair = pairOf(project);
        if (pair == address(0) || pair.code.length == 0) revert NotMigrated();
        if (_isV3(project)) {
            (bool ok, uint256 v3Price) = _v3TwapE36(project, pair, window);
            if (ok) return v3Price;
            uint16 nV3 = count[project];
            if (nV3 == 0) revert NoHistory();
            int56 curTickCum = _v3CurrentTickCumulative(pair);
            return _twapV3(project, pair, curTickCum, window, nV3, requireCoverage);
        }
        uint16 n = count[project];
        if (n == 0) revert NoHistory();
        uint256 currentCumQ112 = _currentCumulativeQ112(project, pair);
        return _twap(project, currentCumQ112, window, n, requireCoverage);
    }

    function _twap(address project, uint256 currentCumQ112, uint32 window, uint16 n, bool requireCoverage)
        private
        view
        returns (uint256 priceE36)
    {
        uint64 nowTs = uint64(block.timestamp);
        Observation storage start = _windowStart(project, window, n, requireCoverage);
        uint64 oldestTs = start.timestamp;
        uint256 oldestCumQ112 = start.cumulativeQ112;
        uint256 elapsed = uint256(nowTs - oldestTs);
        uint256 deltaQ112;
        unchecked {
            deltaQ112 = currentCumQ112 - oldestCumQ112;
        }
        priceE36 = Math.mulDiv(deltaQ112, 1e36, elapsed * Q112);
        if (priceE36 == 0) revert ZeroPrice();
    }

    function _twapV3(
        address project,
        address pair,
        int56 curTickCum,
        uint32 window,
        uint16 n,
        bool requireCoverage
    ) private view returns (uint256 priceE36) {
        uint64 nowTs = uint64(block.timestamp);
        Observation storage start = _windowStart(project, window, n, requireCoverage);
        uint64 oldestTs = start.timestamp;
        int56 oldestTickCum = start.tickCumulative;
        int56 delta;
        unchecked {
            delta = curTickCum - oldestTickCum;
        }
        return _tickDeltaToE36(project, pair, delta, uint256(nowTs - oldestTs));
    }

    /// @dev Search in chronological (logical) order even when the ring wraps. An uncovered
    /// permissive read uses the oldest sample. A covered read requires a sample at or before target.
    function _windowStart(address project, uint32 window, uint16 n, bool requireCoverage)
        private
        view
        returns (Observation storage start)
    {
        uint256 first = n == CAP ? nextIndex[project] : 0;
        uint256 target = block.timestamp > window ? block.timestamp - window : 0;
        uint256 lo;
        uint256 hi = n;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (observations[project][(first + mid) % CAP].timestamp <= target) lo = mid + 1;
            else hi = mid;
        }
        if (lo == 0 && requireCoverage) revert NoHistory();
        uint256 offset = lo == 0 ? 0 : lo - 1;
        start = observations[project][(first + offset) % CAP];
        if (start.timestamp >= block.timestamp) revert NoHistory();
    }
}
