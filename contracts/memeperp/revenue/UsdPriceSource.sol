// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

interface IChainlinkFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

interface IOraclePause {
    function oraclePaused() external view returns (bool);
}

/// @notice USD per whole asset, normalized to 18 decimals. Manual and feed modes are explicit; no fallback.
contract UsdPriceSource is Ownable2Step {
    enum Mode {
        Disabled,
        Chainlink,
        Manual
    }

    struct AssetConfig {
        Mode mode;
        address feed;
        uint64 maxAge;
        bool checkOraclePaused;
    }

    struct Quote {
        uint256 usd18;
        uint64 updatedAt;
    }

    mapping(address => AssetConfig) public assets;
    mapping(address => Quote) public manualPrices;
    mapping(address => bool) public operators;

    error UnauthorizedOperator();
    error InvalidConfiguration();
    error AssetDisabled(address asset);
    error NotManualMode(address asset);
    error InvalidPrice(address asset);
    error StalePrice(address asset, uint256 updatedAt);
    error OraclePaused(address asset);
    error FeedReadFailed(address asset);
    error PauseReadFailed(address asset);

    event OperatorSet(address indexed operator, bool enabled);
    event AssetConfigured(address indexed asset, Mode mode, address feed, uint64 maxAge, bool checkOraclePaused);
    event ManualPriceSet(address indexed asset, uint256 usd18, uint64 observedAt, address indexed operator);

    constructor(address governance) Ownable() {
        _transferOwnership(governance);
    }

    function setOperator(address operator, bool enabled) external onlyOwner {
        if (operator == address(0)) revert InvalidConfiguration();
        operators[operator] = enabled;
        emit OperatorSet(operator, enabled);
    }

    /// @notice Reconfiguration clears any manual quote, so switching modes never revives an old quote.
    function configureAsset(address asset, Mode mode, address feed, uint64 maxAge, bool checkOraclePaused)
        external
        onlyOwner
    {
        if (mode != Mode.Disabled) {
            if (maxAge == 0 || (asset != address(0) && asset.code.length == 0)) revert InvalidConfiguration();
            if (checkOraclePaused && asset == address(0)) revert InvalidConfiguration();
            if (mode == Mode.Chainlink) {
                if (feed.code.length == 0 || IChainlinkFeed(feed).decimals() > 18) revert InvalidConfiguration();
            } else if (feed != address(0)) {
                revert InvalidConfiguration();
            }
        } else if (feed != address(0) || maxAge != 0 || checkOraclePaused) {
            revert InvalidConfiguration();
        }
        assets[asset] = AssetConfig(mode, feed, maxAge, checkOraclePaused);
        delete manualPrices[asset];
        emit AssetConfigured(asset, mode, feed, maxAge, checkOraclePaused);
    }

    /// @notice observedAt is the observation time, not an arbitrary extension of a previous quote.
    function setPrice(address asset, uint256 usd18, uint64 observedAt) external {
        if (!operators[msg.sender] && msg.sender != owner()) revert UnauthorizedOperator();
        AssetConfig memory c = assets[asset];
        if (c.mode != Mode.Manual) revert NotManualMode(asset);
        _checkTime(asset, observedAt, c.maxAge);
        if (usd18 == 0 || observedAt <= manualPrices[asset].updatedAt) revert InvalidPrice(asset);
        _checkPause(asset, c.checkOraclePaused);
        manualPrices[asset] = Quote(usd18, observedAt);
        emit ManualPriceSet(asset, usd18, observedAt, msg.sender);
    }

    function price(address asset) external view returns (uint256 usd18, uint64 updatedAt) {
        AssetConfig memory c = assets[asset];
        if (c.mode == Mode.Disabled) revert AssetDisabled(asset);
        _checkPause(asset, c.checkOraclePaused);
        if (c.mode == Mode.Manual) {
            Quote memory q = manualPrices[asset];
            usd18 = q.usd18;
            updatedAt = q.updatedAt;
        } else {
            uint8 d;
            try IChainlinkFeed(c.feed).decimals() returns (uint8 value) {
                d = value;
            } catch {
                revert FeedReadFailed(asset);
            }
            if (d > 18) revert InvalidPrice(asset);
            try IChainlinkFeed(c.feed).latestRoundData() returns (uint80 round, int256 answer, uint256, uint256 at, uint80 answered) {
                if (answer <= 0 || round == 0 || answered < round || at > type(uint64).max) revert InvalidPrice(asset);
                uint256 scale = 10 ** (18 - d);
                if (uint256(answer) > type(uint256).max / scale) revert InvalidPrice(asset);
                usd18 = uint256(answer) * scale;
                updatedAt = uint64(at);
            } catch {
                revert FeedReadFailed(asset);
            }
        }
        if (usd18 == 0) revert InvalidPrice(asset);
        _checkTime(asset, updatedAt, c.maxAge);
    }

    function _checkTime(address asset, uint256 at, uint64 age) private view {
        if (at == 0 || at > block.timestamp) revert InvalidPrice(asset);
        if (block.timestamp - at > age) revert StalePrice(asset, at);
    }

    function _checkPause(address asset, bool check) private view {
        if (!check) return;
        try IOraclePause(asset).oraclePaused() returns (bool paused) {
            if (paused) revert OraclePaused(asset);
        } catch {
            revert PauseReadFailed(asset);
        }
    }
}
