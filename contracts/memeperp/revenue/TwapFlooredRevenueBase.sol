// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {RevenueBase} from "./RevenueBase.sol";
import {ProjectRegistry} from "./ProjectRegistry.sol";
import {ExecutionGuard} from "./ExecutionGuard.sol";
import {RevenueTypes as T} from "./IRevenue.sol";
import {MemeTwapOracle} from "../oracle/MemeTwapOracle.sol";

/// @notice Adds an independent on-chain MemeTwapOracle price floor to RevenueBase strategies that skip full
/// ExecutionGuard checks. When ExecutionGuard has no explicit PriceRule for a pair, swaps touching the project
/// token must still clear the covered TWAP floor, bounding blast radius even if quoteSigner is compromised.
abstract contract TwapFlooredRevenueBase is RevenueBase {
    uint32 public constant MIN_TWAP_FLOOR_WINDOW = 300;
    uint16 public constant MAX_TWAP_FLOOR_SLIPPAGE_BPS = 5000;
    uint16 public constant DEFAULT_TWAP_DAY_CAP_BPS = 15_000; // buybacks cap 30m TWAP at 1.5x of 24h TWAP

    MemeTwapOracle public twapOracle;
    uint16 public twapMaxSlippageBps;
    uint32 public twapWindow;
    uint16 public twapDayCapBps = DEFAULT_TWAP_DAY_CAP_BPS;

    event TwapFloorUpdated(address indexed oracle, uint16 maxSlippageBps, uint32 window);
    event TwapDayCapUpdated(uint16 previousBps, uint16 newBps);

    constructor(ProjectRegistry r, string memory name) RevenueBase(r, name) {}

    function _checkTwapFloorAdmin() internal view virtual {
        if (msg.sender != registry.owner()) revert Unauthorized();
    }

    /// @notice Configures the on-chain MemeTwapOracle fallback price floor. Passing address(0) disables it.
    function setTwapFloor(MemeTwapOracle oracle_, uint16 maxSlippageBps_, uint32 window_) external {
        _checkTwapFloorAdmin();
        if (address(oracle_) == address(0)) {
            twapOracle = MemeTwapOracle(address(0));
            twapMaxSlippageBps = 0;
            twapWindow = 0;
            emit TwapFloorUpdated(address(0), 0, 0);
            return;
        }
        if (
            address(oracle_).code.length == 0 || maxSlippageBps_ > MAX_TWAP_FLOOR_SLIPPAGE_BPS
                || window_ < MIN_TWAP_FLOOR_WINDOW
        ) revert Invalid();
        twapOracle = oracle_;
        twapMaxSlippageBps = maxSlippageBps_;
        twapWindow = window_;
        emit TwapFloorUpdated(address(oracle_), maxSlippageBps_, window_);
    }

    /// @notice Caps the buyback TWAP reference at `newBps / 10_000` of the 24h covered TWAP (0 disables the 24h cap).
    function setTwapDayCapBps(uint16 newBps) external {
        _checkTwapFloorAdmin();
        if (newBps != 0 && newBps < 10_000) revert Invalid();
        uint16 previous = twapDayCapBps;
        twapDayCapBps = newBps;
        emit TwapDayCapUpdated(previous, newBps);
    }

    /// @notice Preview helper returning whether the TWAP floor applies and the required minimum output.
    function twapFloorMinimumOutput(address project, address assetIn, address assetOut, uint256 amountIn)
        external
        view
        returns (bool active, uint256 minOut)
    {
        return _twapFloorMinimumOutput(project, assetIn, assetOut, amountIn);
    }

    /// @dev Subclasses with a USD price source (CappedBuyback) override this to convert multi-hop buyback inputs
    /// into the project's canonical quote asset.
    function _quoteUsd18(address) internal view virtual returns (bool ok, uint256 usd18) {
        return (false, 0);
    }

    function _hasGuardPriceRule(ExecutionGuard guard, address assetIn, address assetOut) private view returns (bool) {
        if (address(guard) == address(0)) return false;
        (, uint32 maxAge,) = guard.priceRules(guard.pairId(assetIn, assetOut));
        return maxAge != 0;
    }

    function _swap(
        T.ExecutionPlan calldata p,
        bytes calldata route,
        bytes calldata sig,
        uint8 purpose,
        address expectedIn,
        address expectedOut,
        uint256 available
    ) internal override returns (T.ExecutionResult memory result) {
        ExecutionGuard guard = ExecutionGuard(registry.executionGuard());
        bool hasGuardRule = !_requiresExecutionGuard() && _requiresPriceFloor()
            && _hasGuardPriceRule(guard, expectedIn, expectedOut);
        bool twapFloor;
        if (
            !hasGuardRule && !_requiresExecutionGuard() && _requiresPriceFloor() && p.assetIn == expectedIn
                && p.assetOut == expectedOut && p.maxAmountIn != 0 && p.minAmountOut != 0
        ) {
            uint256 twapMin;
            (twapFloor, twapMin) = _twapFloorMinimumOutput(p.project, expectedIn, expectedOut, p.maxAmountIn);
            if (twapFloor && p.minAmountOut < twapMin) revert BadPlan();
        }
        result = super._swap(p, route, sig, purpose, expectedIn, expectedOut, available);
        if (twapFloor && result.actualSpent != p.maxAmountIn) {
            (, uint256 twapMinActual) = _twapFloorMinimumOutput(p.project, expectedIn, expectedOut, result.actualSpent);
            if (result.actualReceived < twapMinActual) revert BadPlan();
        }
    }

    function _twapFloorMinimumOutput(address project, address expectedIn, address expectedOut, uint256 amountIn)
        internal
        view
        returns (bool active, uint256 minOut)
    {
        MemeTwapOracle oracle_ = twapOracle;
        if (address(oracle_) == address(0)) return (false, 0);
        bool selling = expectedIn == project;
        bool buying = expectedOut == project;
        if (!selling && !buying) return (false, 0);

        uint256 twap = oracle_.twapE36Covered(project, twapWindow);
        if (twap == 0) revert BadPlan();
        address quote = registry.quoteAsset(project);

        if (selling) {
            if (expectedOut != quote) revert BadPlan();
            uint256 expectedQuote = Math.mulDiv(amountIn, twap, 1e36);
            minOut = Math.mulDiv(expectedQuote, 10_000 - twapMaxSlippageBps, 10_000);
            if (minOut == 0) revert BadPlan();
            return (true, minOut);
        }

        // Buying meme: cap short-window arithmetic TWAP against 24h covered TWAP when available, so brief upward
        // price spikes cannot inflate the buyback reference price.
        uint16 capBps = twapDayCapBps;
        if (capBps >= 10_000) {
            (bool ok, bytes memory data) =
                address(oracle_).staticcall(abi.encodeCall(MemeTwapOracle.twapE36Covered, (project, 1 days)));
            if (ok && data.length == 32) {
                uint256 dayTwap = abi.decode(data, (uint256));
                if (dayTwap == 0) revert BadPlan();
                uint256 capped = Math.mulDiv(dayTwap, capBps, 10_000);
                if (capped < twap) twap = capped;
            } else {
                // Only tolerate NoHistory for young pools (<24h); fail closed on any other oracle error.
                bytes4 errSel;
                if (data.length >= 4) {
                    assembly ("memory-safe") {
                        errSel := mload(add(data, 32))
                    }
                }
                if (errSel != MemeTwapOracle.NoHistory.selector) revert BadPlan();
            }
        }

        uint256 quoteAmount = amountIn;
        if (expectedIn != quote) {
            (bool okIn, uint256 usdIn) = _quoteUsd18(expectedIn);
            (bool okQuote, uint256 usdQuote) = _quoteUsd18(quote);
            if (!okIn || !okQuote || usdIn == 0 || usdQuote == 0) revert BadPlan();
            uint8 decIn = expectedIn == address(0) ? 18 : IERC20Metadata(expectedIn).decimals();
            uint8 decQuote = quote == address(0) ? 18 : IERC20Metadata(quote).decimals();
            if (decIn > 18 || decQuote > 18) revert BadPlan();
            uint256 valueUsd18 = Math.mulDiv(amountIn, usdIn, 10 ** decIn);
            quoteAmount = Math.mulDiv(valueUsd18, 10 ** decQuote, usdQuote);
            if (quoteAmount == 0) revert BadPlan();
        }

        uint256 expectedMeme = Math.mulDiv(quoteAmount, 1e36, twap);
        minOut = Math.mulDiv(expectedMeme, 10_000 - twapMaxSlippageBps, 10_000);
        if (minOut == 0) revert BadPlan();
        return (true, minOut);
    }
}
