// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TwapFlooredRevenueBase} from "./TwapFlooredRevenueBase.sol";
import {ProjectRegistry} from "./ProjectRegistry.sol";
import {RevenueTypes as T, ICappedBuyback} from "./IRevenue.sol";

interface IBuybackUsdPriceSource {
    function price(address asset) external view returns (uint256 usd18, uint64 updatedAt);
}

interface ICappedBurnable {
    function burn(uint256 amount) external;
}

/// @notice Buys and burns the project meme with a fixed USD execution cap.
contract CappedBuyback is TwapFlooredRevenueBase, ICappedBuyback, Ownable2Step {
    using SafeERC20 for IERC20;

    bytes32 public constant POOL_KIND = keccak256("MEMEPERP_BUYBACK_POOL");
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    error TooEarly();

    uint256 public usdCap = 5000e18;
    IBuybackUsdPriceSource public priceSource;
    uint64 public maxPriceAge;
    uint64 public minInterval = 60;

    mapping(address => mapping(address => mapping(uint64 => uint256))) public budget;
    mapping(address => uint64) public lastBuybackAt;
    mapping(address => uint256) public totalBuybackSpent;
    mapping(address => uint256) public totalBuybackBurned;

    event UsdCapUpdated(uint256 previousCap, uint256 newCap);
    event PriceSourceUpdated(address indexed previousSource, address indexed newSource);
    event MaxPriceAgeUpdated(uint64 previousAge, uint64 newAge);
    event MinIntervalUpdated(uint64 previousInterval, uint64 newInterval);

    constructor(ProjectRegistry r, IBuybackUsdPriceSource source, uint64 age)
        TwapFlooredRevenueBase(r, "MemePerp BuybackPool")
        Ownable()
    {
        if (address(source).code.length == 0 || age == 0) revert Invalid();
        priceSource = source;
        maxPriceAge = age;
        _transferOwnership(msg.sender);
    }

    /// @notice Global per-execution cap for every project selecting this strategy, in USD with 18 decimals.
    function setUsdCap(uint256 newCap) external onlyOwner {
        if (newCap == 0) revert Invalid();
        uint256 previous = usdCap;
        usdCap = newCap;
        emit UsdCapUpdated(previous, newCap);
    }

    /// @notice Maximum USD quote age in seconds, shared by all projects using this strategy.
    function setMaxPriceAge(uint64 newAge) external onlyOwner {
        if (newAge == 0) revert Invalid();
        uint64 previous = maxPriceAge;
        maxPriceAge = newAge;
        emit MaxPriceAgeUpdated(previous, newAge);
    }

    function setMinInterval(uint64 newInterval) external onlyOwner {
        uint64 previous = minInterval;
        minInterval = newInterval;
        emit MinIntervalUpdated(previous, newInterval);
    }

    /// @notice Owner-managed USD oracle adapter shared by all projects selecting this strategy.
    function setPriceSource(IBuybackUsdPriceSource newSource) external onlyOwner {
        if (address(newSource).code.length == 0) revert Invalid();
        address previous = address(priceSource);
        priceSource = newSource;
        emit PriceSourceUpdated(previous, address(newSource));
    }

    // USD spending cap replaces the project's historical pair-price guard. Signature/minOut remain mandatory.
    function _requiresExecutionGuard() internal pure override returns (bool) {
        return false;
    }

    function _requiresPriceFloor() internal pure override returns (bool) {
        return true;
    }

    function _checkTwapFloorAdmin() internal view override {
        if (msg.sender != owner()) revert Unauthorized();
    }

    function _quoteUsd18(address asset) internal view override returns (bool ok, uint256 usd18) {
        try priceSource.price(asset) returns (uint256 p, uint64 at) {
            if (p == 0 || at == 0 || at > block.timestamp || block.timestamp - at > maxPriceAge) {
                return (false, 0);
            }
            return (true, p);
        } catch {
            return (false, 0);
        }
    }

    // Empty config means outer-pool-only.
    function validateConfig(address, address, bytes calldata config) external pure {
        if (config.length == 0) return;
        if (config.length != 32) revert Invalid();
        abi.decode(config, (bool));
    }

    function collectBudget(address project, address asset, uint64 version)
        external
        nonReentrant
        returns (uint256 amount)
    {
        amount = _collectBudget(project, asset, version);
        budget[project][asset][version] += amount;
        emit BudgetReceived(project, asset, version, amount);
    }

    function executionLimit(address project, address asset, uint64 version) public view returns (uint256) {
        (uint256 usd18, uint64 at) = priceSource.price(asset);
        if (usd18 == 0 || at == 0 || at > block.timestamp || block.timestamp - at > maxPriceAge) revert Invalid();
        uint8 decimals_ = asset == address(0) ? 18 : IERC20Metadata(asset).decimals();
        if (decimals_ > 18) revert Invalid();
        return Math.min(budget[project][asset][version], Math.mulDiv(usdCap, 10 ** decimals_, usd18));
    }

    /// @dev Platform tokens burn. Imported tokens may have no public burn: their bought tokens go to the dead address.
    function _retire(address project, uint256 amount) private {
        uint256 balance = _balance(project);
        if (registry.isExternal(project)) {
            uint256 deadBefore = IERC20(project).balanceOf(DEAD);
            IERC20(project).safeTransfer(DEAD, amount);
            if (_balance(project) + amount != balance || IERC20(project).balanceOf(DEAD) != deadBefore + amount) {
                revert TransferMismatch();
            }
            return;
        }
        uint256 supply = IERC20(project).totalSupply();
        ICappedBurnable(project).burn(amount);
        if (_balance(project) + amount != balance || IERC20(project).totalSupply() + amount != supply) {
            revert TransferMismatch();
        }
    }

    function executeBuyback(T.ExecutionPlan calldata p, bytes calldata route, bytes calldata sig)
        external
        nonReentrant
        executor(p.project)
        returns (T.ExecutionResult memory r)
    {
        (bytes32 poolRef,) = registry.poolOf(p.project);
        if (poolRef == 0) revert Invalid();
        uint64 lastAt = lastBuybackAt[p.project];
        if (lastAt != 0 && block.timestamp < uint256(lastAt) + minInterval) revert TooEarly();
        // Match upstream: full bounded budget is requested; adapters may refund unused input.
        // Registry.maxBatchInput still applies in _swap and must accommodate this amount.
        uint64 version = p.policyVersion;
        address assetIn = p.assetIn;
        uint256 limit = executionLimit(p.project, assetIn, version);
        if (p.maxAmountIn == 0 || p.maxAmountIn > limit) revert BadPlan();
        uint256 available = budget[p.project][assetIn][version];
        r = _swap(p, route, sig, T.BUYBACK, assetIn, p.project, available);
        lastBuybackAt[p.project] = uint64(block.timestamp);
        budget[p.project][assetIn][version] = available - r.actualSpent;
        _retire(p.project, r.actualReceived);
        totalLiability[p.project] -= r.actualReceived;
        totalBuybackSpent[p.project] += r.actualSpent;
        totalBuybackBurned[p.project] += r.actualReceived;
        emit BuybackExecuted(p.project, p.policyVersion, p.nonce, r.actualSpent, r.actualReceived);
    }
}
