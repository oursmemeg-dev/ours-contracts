// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {RevenueBase} from "./RevenueBase.sol";
import {ProjectRegistry} from "./ProjectRegistry.sol";
import {RevenueTypes as T} from "./IRevenue.sol";
import {IMarketRegistry} from "../interfaces/IMarketRegistry.sol";

interface IPoolDonatorV2 {
    function donate(address perpMarket, uint256 usdc) external;
}

interface IMarketRegistryTokens {
    function marketsOfToken(address token) external view returns (address[] memory);
}

interface IDonatorDataStore {
    function dataStore() external view returns (address);
}

interface IPerpMarketDataStore {
    function getAddress(bytes32 key) external view returns (address);
    function getUint(bytes32 key) external view returns (uint256);
    function getBool(bytes32 key) external view returns (bool);
}

/// @notice LP leg: converts project revenue into USDC and donates it across the project's active USDC-margined OLP pools
/// pro-rata by `poolAmount` (with rounding remainder going to the primary pool, equal split fallback when total
/// `poolAmount == 0`, and per-pool `try/catch` isolation so one unhealthy submarket cannot block project LP revenue).
contract OlpDonationStrategy is RevenueBase, Ownable2Step {
    using SafeERC20 for IERC20;

    error NoMarket();
    error WrongAsset();
    error DonationFailed();

    bytes32 private constant LONG_TOKEN_KEY = keccak256(abi.encode("LONG_TOKEN"));
    bytes32 private constant SHORT_TOKEN_KEY = keccak256(abi.encode("SHORT_TOKEN"));
    bytes32 private constant IS_MARKET_DISABLED_KEY = keccak256(abi.encode("IS_MARKET_DISABLED"));
    bytes32 private constant POOL_AMOUNT_KEY = keccak256(abi.encode("POOL_AMOUNT"));

    IMarketRegistry public immutable markets;
    IPoolDonatorV2 public immutable donator;
    IERC20 public immutable usdc;
    address public reserve;

    mapping(address => mapping(address => mapping(uint64 => uint256))) public budget;

    event BudgetReceived(address indexed project, address indexed asset, uint64 indexed version, uint256 amount);
    event Donated(address indexed project, address indexed market, uint256 usdc);
    event SubmarketDonationSkipped(address indexed project, address indexed market, uint256 usdc);
    event FallbackToReserve(address indexed project, address indexed asset, uint256 amount);
    event ReserveUpdated(address indexed previousReserve, address indexed newReserve);

    constructor(ProjectRegistry r, IMarketRegistry markets_, IPoolDonatorV2 donator_, IERC20 usdc_, address reserve_)
        RevenueBase(r, "MemePerp OlpDonation")
        Ownable()
    {
        if (
            address(markets_) == address(0) || address(donator_) == address(0) || address(usdc_) == address(0)
                || reserve_ == address(0)
        ) revert Invalid();
        markets = markets_;
        donator = donator_;
        usdc = usdc_;
        reserve = reserve_;
        emit ReserveUpdated(address(0), reserve_);
        _transferOwnership(msg.sender);
    }

    function setReserve(address newReserve) external onlyOwner {
        if (newReserve == address(0)) revert Invalid();
        address previous = reserve;
        reserve = newReserve;
        emit ReserveUpdated(previous, newReserve);
    }

    function renounceOwnership() public override onlyOwner {
        revert Invalid();
    }

    function _requiresExecutionGuard() internal pure override returns (bool) {
        return false;
    }

    function _requiresPriceFloor() internal pure override returns (bool) {
        return true;
    }

    function validateConfig(address, address, bytes calldata config) external pure {
        if (config.length != 0) revert Invalid();
    }

    /// @notice Primary active USDC-margined market of `project` (kept for backward compatibility and preflight checks).
    function marketOf(address project) public view returns (address market) {
        (address[] memory active,,) = usdcMarketsOf(project);
        return active[0];
    }

    /// @notice Returns every active single-token USDC market of `project` alongside its current `poolAmount` weight.
    function usdcMarketsOf(address project)
        public
        view
        returns (address[] memory activeMarkets, uint256[] memory weights, uint256 totalWeight)
    {
        address[] memory list;
        try IMarketRegistryTokens(address(markets)).marketsOfToken(project) returns (address[] memory l) {
            list = l;
        } catch {}

        address store;
        try IDonatorDataStore(address(donator)).dataStore() returns (address s) {
            store = s;
        } catch {}

        if (list.length > 0) {
            address[] memory candidates = new address[](list.length);
            uint256[] memory candidateWeights = new uint256[](list.length);
            uint256 count;

            for (uint256 i; i < list.length; ++i) {
                address m = list[i];
                if (m == address(0)) continue;
                if (!_isEligibleUsdcMarket(store, m)) continue;
                uint256 w = store != address(0)
                    ? IPerpMarketDataStore(store).getUint(keccak256(abi.encode(POOL_AMOUNT_KEY, m, address(usdc))))
                    : 0;
                candidates[count] = m;
                candidateWeights[count] = w;
                totalWeight += w;
                ++count;
            }
            if (count == 0) revert NoMarket();

            activeMarkets = new address[](count);
            weights = new uint256[](count);
            for (uint256 i; i < count; ++i) {
                activeMarkets[i] = candidates[i];
                weights[i] = candidateWeights[i];
            }
            return (activeMarkets, weights, totalWeight);
        }

        address fallbackMarket = markets.marketOfModule(project);
        if (fallbackMarket == address(0)) revert NoMarket();
        activeMarkets = new address[](1);
        weights = new uint256[](1);
        activeMarkets[0] = fallbackMarket;
        if (store != address(0)) {
            uint256 w = IPerpMarketDataStore(store).getUint(
                keccak256(abi.encode(POOL_AMOUNT_KEY, fallbackMarket, address(usdc)))
            );
            weights[0] = w;
            totalWeight = w;
        }
    }

    function _isEligibleUsdcMarket(address store, address m) private view returns (bool) {
        // Skip deployed OLP market tokens whose total supply is 0 (unseeded or fully drained pool).
        if (m.code.length > 0) {
            (bool ok, bytes memory supplyData) = m.staticcall(abi.encodeWithSelector(IERC20.totalSupply.selector));
            if (ok && supplyData.length >= 32 && abi.decode(supplyData, (uint256)) == 0) {
                return false;
            }
        }
        if (store != address(0)) {
            if (IPerpMarketDataStore(store).getBool(keccak256(abi.encode(IS_MARKET_DISABLED_KEY, m)))) {
                return false;
            }
            address longToken = IPerpMarketDataStore(store).getAddress(keccak256(abi.encode(m, LONG_TOKEN_KEY)));
            address shortToken = IPerpMarketDataStore(store).getAddress(keccak256(abi.encode(m, SHORT_TOKEN_KEY)));
            // Single-token USDC market: longToken == usdc, and shortToken == usdc (or unset in minimal unit-test mocks).
            return longToken == address(usdc) && (shortToken == address(usdc) || shortToken == address(0));
        }
        address dist = markets.modules(m).distributor;
        if (dist != address(0)) {
            (bool ok, bytes memory data) = dist.staticcall(abi.encodeWithSignature("usdc()"));
            if (ok && data.length >= 32 && abi.decode(data, (address)) == address(usdc)) {
                return true;
            }
        }
        return false;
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

    /// @notice Donates an existing USDC budget. Permissionless: destinations are the project's active USDC OLP pools.
    function donateUSDC(address project, uint64 version) external nonReentrant returns (uint256 amount) {
        amount = budget[project][address(usdc)][version];
        if (amount == 0) revert Insufficient();
        budget[project][address(usdc)][version] = 0;
        _donate(project, amount);
    }

    /// @notice Signed RWA (or other allowed asset) -> USDC conversion followed by an OLP donation.
    function executeDonation(T.ExecutionPlan calldata p, bytes calldata route, bytes calldata signature)
        external
        nonReentrant
        executor(p.project)
        returns (T.ExecutionResult memory r)
    {
        if (p.assetIn == address(usdc) || p.assetOut != address(usdc) || p.purpose != T.DONATE_LP) revert WrongAsset();
        marketOf(p.project);
        uint256 available = budget[p.project][p.assetIn][p.policyVersion];
        r = _swap(p, route, signature, T.DONATE_LP, p.assetIn, address(usdc), available);
        budget[p.project][p.assetIn][p.policyVersion] = available - r.actualSpent;
        _donate(p.project, r.actualReceived);
    }

    /// @notice No route / paused conversion: return the unpaid budget to the protocol reserve.
    function fallbackToReserve(address project, address asset, uint64 version) external onlyOwner nonReentrant {
        uint256 amount = budget[project][asset][version];
        if (amount == 0) revert Insufficient();
        budget[project][asset][version] = 0;
        _send(asset, reserve, amount);
        emit FallbackToReserve(project, asset, amount);
    }

    function _donate(address project, uint256 amount) private {
        if (amount == 0) return;
        (address[] memory active, uint256[] memory weights, uint256 totalWeight) = usdcMarketsOf(project);
        uint256 n = active.length;
        if (n == 1) {
            totalLiability[address(usdc)] -= amount;
            usdc.forceApprove(address(donator), amount);
            donator.donate(active[0], amount);
            usdc.forceApprove(address(donator), 0);
            emit Donated(project, active[0], amount);
            return;
        }

        uint256[] memory planned = new uint256[](n);
        uint256 tailAllocated;
        for (uint256 i = 1; i < n; ++i) {
            uint256 share = totalWeight > 0 ? Math.mulDiv(amount, weights[i], totalWeight) : (amount / n);
            planned[i] = share;
            tailAllocated += share;
        }
        // Rounding dust goes to the primary pool (active[0]) under normal execution.
        planned[0] = amount - tailAllocated;

        uint256 distributed;
        uint256 carry;
        address fallbackHealthy;

        for (uint256 i; i < n; ++i) {
            uint256 share = planned[i] + carry;
            if (share == 0) continue;
            usdc.forceApprove(address(donator), share);
            try donator.donate(active[i], share) {
                carry = 0;
                distributed += share;
                if (fallbackHealthy == address(0)) fallbackHealthy = active[i];
                emit Donated(project, active[i], share);
            } catch {
                usdc.forceApprove(address(donator), 0);
                carry = share;
                emit SubmarketDonationSkipped(project, active[i], share);
            }
        }

        // If the last submarket failed while an earlier submarket succeeded, route the leftover carry to the healthy pool
        // so `distributed == amount` holds with 0-wei discrepancy.
        if (carry > 0 && fallbackHealthy != address(0)) {
            uint256 extra = carry;
            usdc.forceApprove(address(donator), extra);
            try donator.donate(fallbackHealthy, extra) {
                distributed += extra;
                carry = 0;
                emit Donated(project, fallbackHealthy, extra);
            } catch {
                usdc.forceApprove(address(donator), 0);
            }
        }

        usdc.forceApprove(address(donator), 0);
        if (distributed != amount) revert DonationFailed();
        totalLiability[address(usdc)] -= distributed;
    }
}
