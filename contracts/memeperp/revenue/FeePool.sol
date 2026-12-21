// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TwapFlooredRevenueBase} from "./TwapFlooredRevenueBase.sol";
import {ProjectRegistry} from "./ProjectRegistry.sol";
import {RevenueTypes as T, IFeePool} from "./IRevenue.sol";

/// @notice Custodies fees and allocates budgets without calling strategy code.
contract FeePool is TwapFlooredRevenueBase, IFeePool {
    bytes32 public constant POOL_KIND = keccak256("MEMEPERP_FEE_POOL");

    struct Totals {
        uint256 gross;
        uint256 platform;
        uint256 strategies;
        uint256 dust;
    }

    /// @dev Fee streams. MEME = curve / tax processor / LP locker fees (split by weightBps);
    /// PERP = PerpFeeRouter USDC (split by perpWeightBps). Each stream has its own books.
    uint8 public constant STREAM_MEME = 0;
    uint8 public constant STREAM_PERP = 1;

    // Meme stream (kept under the original names so existing readers keep working).
    mapping(address => mapping(address => mapping(uint64 => uint256))) public pendingFees;
    mapping(address => mapping(address => uint256)) public claimableIncome;
    mapping(address => mapping(address => mapping(uint64 => Totals))) public totals;
    mapping(address => mapping(address => mapping(address => uint256))) public strategyAllocated;
    mapping(address => mapping(address => mapping(address => mapping(uint64 => uint256))))
        public strategyAllocatedByVersion;
    mapping(address => mapping(address => mapping(address => uint256))) public strategyClaimable;
    // Per-asset fees withheld until successful canonical pair migration; not rounding dust.
    mapping(address => mapping(address => mapping(uint64 => uint256))) public lockedProjectFees;

    // Perp stream books.
    mapping(address => mapping(address => mapping(uint64 => uint256))) public pendingPerpFees;
    mapping(address => mapping(address => mapping(uint64 => Totals))) public perpTotals;
    mapping(address => mapping(address => mapping(address => uint256))) public perpStrategyAllocated;
    mapping(address => mapping(address => mapping(address => mapping(uint64 => uint256))))
        public perpStrategyAllocatedByVersion;
    mapping(address => mapping(address => mapping(uint64 => uint256))) public lockedPerpFees;

    event ProjectFeesLocked(address indexed project, address indexed asset, uint64 indexed version, uint256 totalLocked);
    event PerpFeesLocked(address indexed project, address indexed asset, uint64 indexed version, uint256 totalLocked);
    event StreamDistributed(
        address indexed project, address indexed asset, uint64 indexed version, uint8 stream, uint256 gross
    );

    constructor(ProjectRegistry r) TwapFlooredRevenueBase(r, "MemePerp FeePool") {}

    function canDistribute(address project, address asset, uint64 version) external view returns (bool) {
        if (pendingFees[project][asset][version] != 0 || pendingPerpFees[project][asset][version] != 0) return true;
        return registry.isMigrated(project)
            && (lockedProjectFees[project][asset][version] != 0 || lockedPerpFees[project][asset][version] != 0);
    }

    // Fee normalization uses a signed minimum output; no historical-price or spending Guard.
    function _requiresExecutionGuard() internal pure override returns (bool) {
        return false;
    }

    // No spend caps here, but the swap must clear the guard's reporter price floor.
    function _requiresPriceFloor() internal pure override returns (bool) {
        return true;
    }

    function creditFees(address project, address asset, uint64 version, uint256 amount) external payable nonReentrant {
        if (!registry.isFeeSource(project, msg.sender) || address(this) != registry.feePool()) revert Unauthorized();
        _policy(project, version);
        if (asset != project && !registry.allowedAssets(asset)) revert Invalid();
        _receiveExact(asset, amount);
        if (registry.isPerpRouter(project, msg.sender)) {
            pendingPerpFees[project][asset][version] += amount;
        } else {
            pendingFees[project][asset][version] += amount;
        }
        emit FeesCredited(project, asset, version, msg.sender, amount);
    }

    function normalizeFees(T.ExecutionPlan calldata p, bytes calldata route, bytes calldata sig)
        external
        nonReentrant
        executor(p.project)
        returns (T.ExecutionResult memory r)
    {
        if (!registry.isMigrated(p.project)) revert Invalid();
        r = _swap(
            p,
            route,
            sig,
            T.NORMALIZE_FEES,
            p.project,
            registry.quoteAsset(p.project),
            pendingFees[p.project][p.project][p.policyVersion]
        );
        pendingFees[p.project][p.project][p.policyVersion] -= r.actualSpent;
        pendingFees[p.project][p.assetOut][p.policyVersion] += r.actualReceived;
        emit FeesNormalized(p.project, p.policyVersion, p.assetIn, p.assetOut, r.actualSpent, r.actualReceived);
    }

    function distribute(address project, address asset, uint64 version) external nonReentrant {
        T.PolicyVersion memory pv = _policy(project, version);
        bool migrated = registry.isMigrated(project);
        bool memeDone = _distributeStream(STREAM_MEME, pv, project, asset, version, migrated);
        bool perpDone = _distributeStream(STREAM_PERP, pv, project, asset, version, migrated);
        if (!memeDone && !perpDone) revert Insufficient();
    }

    /// @return done false when the stream had nothing to distribute (no pending and nothing to release).
    function _distributeStream(
        uint8 stream,
        T.PolicyVersion memory pv,
        address project,
        address asset,
        uint64 version,
        bool migrated
    ) private returns (bool done) {
        bool perp = stream == STREAM_PERP;
        mapping(address => mapping(address => mapping(uint64 => uint256))) storage pending =
            perp ? pendingPerpFees : pendingFees;
        mapping(address => mapping(address => mapping(uint64 => uint256))) storage locked =
            perp ? lockedPerpFees : lockedProjectFees;
        mapping(address => mapping(address => mapping(uint64 => Totals))) storage book = perp ? perpTotals : totals;
        mapping(address => mapping(address => mapping(address => uint256))) storage allocated =
            perp ? perpStrategyAllocated : strategyAllocated;
        mapping(address => mapping(address => mapping(address => mapping(uint64 => uint256)))) storage allocatedVer =
            perp ? perpStrategyAllocatedByVersion : strategyAllocatedByVersion;

        uint256 amount = pending[project][asset][version];
        if (amount == 0 && (!migrated || locked[project][asset][version] == 0)) return false;
        pending[project][asset][version] = 0;
        Totals memory old = book[project][asset][version];
        Totals memory n;
        n.gross = old.gross + amount;
        n.platform = Math.mulDiv(n.gross, pv.platformBps, 10_000);
        uint256 rest = n.gross - n.platform;
        address[] memory modules = registry.strategiesOf(project);
        for (uint256 i; migrated && i < modules.length; ++i) {
            T.StrategyAllocation memory item = pv.policy.strategies[i];
            uint256 target = Math.mulDiv(rest, perp ? item.perpWeightBps : item.weightBps, 10_000);
            uint256 added = target - allocatedVer[project][modules[i]][asset][version];
            n.strategies += target;
            if (added == 0) continue;
            allocatedVer[project][modules[i]][asset][version] = target;
            allocated[project][modules[i]][asset] += added;
            strategyClaimable[project][modules[i]][asset] += added;
            emit StrategyBudgetAllocated(project, modules[i], asset, added);
        }
        n.dust = migrated ? rest - n.strategies : 0;
        locked[project][asset][version] = migrated ? 0 : rest;
        if (!migrated) {
            if (perp) emit PerpFeesLocked(project, asset, version, rest);
            else emit ProjectFeesLocked(project, asset, version, rest);
        }
        book[project][asset][version] = n;
        // rounding dust of the cumulative strategy split stays in the pool: it is not monotonic (a later distribution
        // can absorb it into a strategy's cumulative target), so paying it out would double-allocate or underflow
        claimableIncome[pv.platformRecipient][asset] += n.platform - old.platform;
        emit FeesDistributed(
            project, asset, version, amount, n.platform - old.platform, n.strategies - old.strategies, n.dust
        );
        emit StreamDistributed(project, asset, version, stream, amount);
        return true;
    }

    function claimStrategyBudget(address project, address asset, uint64 version)
        external
        nonReentrant
        returns (uint256 amount)
    {
        _policy(project, version);
        if (!registry.canExecuteStrategy(project, msg.sender)) revert Unauthorized();
        amount = strategyClaimable[project][msg.sender][asset];
        if (amount == 0) revert Insufficient();
        strategyClaimable[project][msg.sender][asset] = 0;
        _send(asset, msg.sender, amount);
        emit StrategyBudgetClaimed(project, msg.sender, asset, amount);
    }

    function claimIncome(address asset) external nonReentrant returns (uint256 amount) {
        amount = claimableIncome[msg.sender][asset];
        if (amount == 0) revert Insufficient();
        claimableIncome[msg.sender][asset] = 0;
        _send(asset, msg.sender, amount);
        emit IncomeClaimed(msg.sender, asset, amount);
    }
}
