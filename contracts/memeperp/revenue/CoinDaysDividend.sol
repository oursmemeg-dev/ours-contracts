// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RevenueBase} from "./RevenueBase.sol";
import {ProjectRegistry} from "./ProjectRegistry.sol";
import {CoinDaysWeights} from "./CoinDaysWeights.sol";
import {RevenueTypes as T} from "./IRevenue.sol";

/// @notice Holder dividend on wallet-level capped coin-days (7-day 1.2x compounding accrual up to `bonusDuration` / `maxDuration`, default 7 days).
/// Rewards are kept per asset; a single checkpoint snapshots every funded asset under the same id.
contract CoinDaysDividend is RevenueBase {
    error AccountHoldsTokens(address account);

    // Every project's weights/incentive contract is an EIP-1167 clone of this implementation (unified with LossMining in full-stack deployments).
    address public weightsImplementation;
    /// @dev Cap duration (seconds) shared by this stack's CoinDaysWeights / unified LossMining implementation; name retained for ABI compatibility.
    uint64 public immutable bonusDuration;
    mapping(address => CoinDaysWeights) public weightsOf;
    mapping(address => address) private _preparedObserver;

    /// @notice Strategy config prefix supporting initial dividend-excluded addresses at launch: abi.encode(CONFIG_V2_MAGIC, assets, initialExcluded).
    bytes32 public constant CONFIG_V2_MAGIC = keccak256("COINDAYS_CONFIG_V2");
    uint256 public constant MAX_PROJECT_EXCLUSIONS = 20;

    mapping(address => address[]) private _projectExcluded;
    mapping(address => mapping(address => bool)) public isProjectExcluded;

    struct Distribution {
        uint256 amount;
        uint256 totalWeight;
    }

    mapping(address => mapping(address => mapping(uint64 => uint256))) public budget;
    mapping(address => mapping(address => uint256)) public rewardInventory;
    mapping(address => mapping(address => uint256)) public outstanding;
    mapping(address => mapping(address => mapping(uint64 => Distribution))) public distributions;
    mapping(address => mapping(address => uint64[])) private _assetSnapshots;
    mapping(address => mapping(address => mapping(address => uint64))) public lastClaimedSnapshot;
    mapping(address => mapping(address => mapping(address => uint256))) public totalClaimed;
    mapping(address => mapping(address => mapping(address => uint256))) public fractionalCredit;

    uint256 private constant FRACTION_SCALE = 1e27;
    uint256 private constant MAX_REWARD_ASSETS = 8;

    event WeightsCreated(address indexed project, address indexed weights);
    event WeightsImplementationSet(address indexed implementation);
    event ProjectExclusionAdded(address indexed project, address indexed account, address indexed addedBy);
    event BudgetReceived(address indexed project, address indexed asset, uint64 version, uint256 amount);
    event RewardAcquired(address indexed project, address indexed asset, uint256 spent, uint256 received);
    event RewardFunded(address indexed project, address indexed asset, address indexed from, uint256 amount);
    event DividendSnapshot(
        address indexed project, address indexed asset, uint64 indexed id, uint256 amount, uint256 totalWeight
    );
    event DividendClaimed(
        address indexed project, address indexed asset, address indexed account, uint64 throughSnapshot, uint256 amount
    );

    constructor(ProjectRegistry r, uint64 bonusDuration_) RevenueBase(r, "MemePerp CoinDaysDividend") {
        bonusDuration = bonusDuration_;
        weightsImplementation = address(new CoinDaysWeights(bonusDuration_));
    }

    function maxDuration() external view returns (uint64) {
        return bonusDuration;
    }

    function dividendRulesVersion() external pure returns (uint256) {
        return 4;
    }

    /// @notice Points new projects at the unified per-project incentive implementation (`LossMining`), so each project
    /// deploys strictly one EIP-1167 clone for both LossMining and 7-day 1.2x coin-day holder dividends.
    function setWeightsImplementation(address implementation) external {
        if (msg.sender != registry.owner()) revert Unauthorized();
        if (
            implementation == address(0) || implementation.code.length == 0
                || CoinDaysWeights(implementation).maxDuration() != bonusDuration
        ) revert Invalid();
        weightsImplementation = implementation;
        emit WeightsImplementationSet(implementation);
    }

    function _isCloneOf(address candidate, address impl) private view returns (bool) {
        if (impl == address(0) || candidate.code.length != 45) return false;
        return candidate.codehash
            == keccak256(abi.encodePacked(hex"363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3"));
    }

    /// @notice Pre-binds a unified per-project `LossMining` clone created by `MemeLaunchExtension` before `MemeToken.configureObservers` runs.
    function prepareObserver(address project, address observer) external returns (bool) {
        if (msg.sender != registry.launchFactory()) revert Unauthorized();
        if (project == address(0) || address(weightsOf[project]) != address(0)) return false;
        if (!_isCloneOf(observer, weightsImplementation)) return false;
        _preparedObserver[project] = observer;
        return true;
    }

    function requiresTokenObserver() external pure returns (bool) {
        return true;
    }

    function requiresTokenDividend() external pure returns (bool) {
        return true;
    }

    function createTokenObserver(address[] calldata system) external returns (address) {
        address project = msg.sender;
        if (
            registry.dividendOf(project) != address(this) || address(weightsOf[project]) != address(0)
                || IERC20(project).balanceOf(registry.curveOf(project)) != IERC20(project).totalSupply()
        ) revert Invalid();
        (, address[] memory initialExcluded) = _decodeConfig(registry.strategyConfig(project, address(this)));
        address controller = registry.controllerOf(project);
        uint256 hasCtrl = controller != address(0) ? 1 : 0;
        address[] memory allExcluded = new address[](system.length + hasCtrl + initialExcluded.length);
        for (uint256 i; i < system.length; ++i) allExcluded[i] = system[i];
        if (hasCtrl != 0) {
            allExcluded[system.length] = controller;
            isProjectExcluded[project][controller] = true;
            _projectExcluded[project].push(controller);
            emit ProjectExclusionAdded(project, controller, controller);
        }
        for (uint256 i; i < initialExcluded.length; ++i) {
            address acc = initialExcluded[i];
            allExcluded[system.length + hasCtrl + i] = acc;
            if (!isProjectExcluded[project][acc]) {
                isProjectExcluded[project][acc] = true;
                _projectExcluded[project].push(acc);
                emit ProjectExclusionAdded(project, acc, controller);
            }
        }
        address pre = _preparedObserver[project];
        CoinDaysWeights weights;
        if (pre != address(0)) {
            delete _preparedObserver[project];
            weights = CoinDaysWeights(pre);
        } else {
            weights = CoinDaysWeights(Clones.clone(weightsImplementation));
        }
        weights.initialize(project, address(this), allExcluded);
        weightsOf[project] = weights;
        emit WeightsCreated(project, address(weights));
        return address(weights);
    }

    function getProjectExcluded(address project) external view returns (address[] memory) {
        return _projectExcluded[project];
    }

    function setWeightExcluded(address project, address account, bool excluded_) external {
        if (msg.sender != registry.owner()) revert Unauthorized();
        if (!excluded_ && isProjectExcluded[project][account]) revert Invalid();
        CoinDaysWeights weights = weightsOf[project];
        if (address(weights) == address(0)) revert Invalid();
        weights.setExcluded(account, excluded_);
    }

    /// @notice Permissionlessly syncs and excludes a pre-funded deterministic CREATE2 AMM pair on `project`'s weights.
    function syncAccount(address project, address account) external returns (bool) {
        CoinDaysWeights weights = weightsOf[project];
        if (address(weights) == address(0)) revert Invalid();
        return weights.syncAccount(account);
    }

    /// @notice Allows the project controller or platform governance to append addresses excluded from holder dividends (append-only, up to MAX_PROJECT_EXCLUSIONS).
    /// @dev Non-governance callers may only exclude their own wallet, addresses holding zero tokens (e.g., treasury/distribution wallets), LP pools, or project system contracts, preventing arbitrary blacklisting of ordinary holders.
    function addWeightExcluded(address project, address[] calldata accounts) external {
        bool isGov = msg.sender == registry.owner();
        address controller = registry.dividendOf(project) == address(this) ? registry.controllerOf(project) : address(0);
        if (!isGov && (controller == address(0) || msg.sender != controller)) revert Unauthorized();
        CoinDaysWeights weights = weightsOf[project];
        if (address(weights) == address(0) || accounts.length == 0) revert Invalid();

        for (uint256 i; i < accounts.length; ++i) {
            address acc = accounts[i];
            if (
                acc == address(0) || acc == address(0xdead) || acc == project || acc == address(this)
                    || acc == address(weights)
            ) revert Invalid();
            if (isProjectExcluded[project][acc]) continue;
            if (_projectExcluded[project].length >= MAX_PROJECT_EXCLUSIONS) revert Invalid();
            if (
                !isGov && acc != msg.sender && IERC20(project).balanceOf(acc) != 0
                    && !_isAllowedNonZeroTarget(project, acc, weights)
            ) {
                revert AccountHoldsTokens(acc);
            }
            isProjectExcluded[project][acc] = true;
            _projectExcluded[project].push(acc);
            weights.setExcluded(acc, true);
            emit ProjectExclusionAdded(project, acc, msg.sender);
        }
    }

    function _isAllowedNonZeroTarget(address project, address acc, CoinDaysWeights weights) private view returns (bool) {
        (, address locker) = registry.poolOf(project);
        if (
            acc == locker || acc == registry.curveOf(project) || acc == registry.feePool()
                || registry.selectedStrategy(project, acc) || registry.isFeeSource(project, acc)
        ) return true;
        return weights.isTokenPool(acc);
    }

    // Requirement: retain signed execution/minOut, but no independent reference-price/cooldown guard for this strategy.
    function _requiresExecutionGuard() internal pure override returns (bool) {
        return false;
    }

    // No spend caps here, but the swap must clear the guard's reporter price floor.
    function _requiresPriceFloor() internal pure override returns (bool) {
        return true;
    }

    function _decodeConfig(bytes memory config)
        private
        pure
        returns (address[] memory assets, address[] memory initialExcluded)
    {
        if (config.length == 32) {
            assets = new address[](1);
            assets[0] = abi.decode(config, (address));
            initialExcluded = new address[](0);
            return (assets, initialExcluded);
        }
        if (config.length >= 96) {
            bytes32 word0;
            assembly ("memory-safe") {
                word0 := mload(add(config, 32))
            }
            if (word0 == CONFIG_V2_MAGIC) {
                (, assets, initialExcluded) = abi.decode(config, (bytes32, address[], address[]));
                return (assets, initialExcluded);
            }
        }
        assets = abi.decode(config, (address[]));
        initialExcluded = new address[](0);
    }

    function _configAssets(bytes memory config) private pure returns (address[] memory assets) {
        (assets,) = _decodeConfig(config);
    }

    function validateConfig(address project, address, bytes calldata config) external view {
        (address[] memory assets, address[] memory initialExcluded) = _decodeConfig(config);
        if (assets.length == 0 || assets.length > MAX_REWARD_ASSETS) revert Invalid();
        for (uint256 i; i < assets.length; ++i) {
            address asset = assets[i];
            if (asset == project || !registry.allowedAssets(asset)) revert Invalid();
            for (uint256 j; j < i; ++j) if (assets[j] == asset) revert Invalid();
        }
        if (initialExcluded.length > MAX_PROJECT_EXCLUSIONS) revert Invalid();
        for (uint256 i; i < initialExcluded.length; ++i) {
            address acc = initialExcluded[i];
            if (acc == address(0) || acc == address(0xdead) || acc == project || acc == address(this)) revert Invalid();
            for (uint256 j; j < i; ++j) if (initialExcluded[j] == acc) revert Invalid();
        }
    }

    /// @notice The configured reward assets, plus the token itself (funded in the meme by its coin-margined market).
    function rewardAssets(address project) public view returns (address[] memory assets) {
        address[] memory configured = _configAssets(registry.strategyConfig(project, address(this)));
        for (uint256 i; i < configured.length; ++i) if (configured[i] == project) return configured;
        assets = new address[](configured.length + 1);
        for (uint256 i; i < configured.length; ++i) assets[i] = configured[i];
        assets[configured.length] = project;
    }

    /// @notice Funds the dividend share of a meme coin-margined market's fees, denominated in the meme token itself
    /// (CoinFeeRouter). Paid out at the next snapshot like any other reward asset.
    function fundReward(address project, address asset, uint256 amount) external {
        if (asset != project || registry.dividendOf(project) != address(this)) revert Invalid();
        _receiveExact(asset, amount);
        rewardInventory[project][asset] += amount;
        emit RewardFunded(project, asset, msg.sender, amount);
    }

    function _isRewardAsset(address project, address asset) private view returns (bool) {
        address[] memory assets = rewardAssets(project);
        for (uint256 i; i < assets.length; ++i) if (assets[i] == asset) return true;
        return false;
    }

    // Anyone may move the fixed budget; _collectBudget still checks selection and pause state.
    function collectBudget(address project, address asset, uint64 version)
        external
        nonReentrant
        returns (uint256 amount)
    {
        amount = _collectBudget(project, asset, version);
        if (_isRewardAsset(project, asset)) rewardInventory[project][asset] += amount;
        else budget[project][asset][version] += amount;
        emit BudgetReceived(project, asset, version, amount);
    }

    function acquireReward(T.ExecutionPlan calldata p, bytes calldata route, bytes calldata sig)
        external
        nonReentrant
        executor(p.project)
        returns (T.ExecutionResult memory r)
    {
        if (!_isRewardAsset(p.project, p.assetOut) || p.assetIn == p.assetOut) revert Invalid();
        r = _swap(
            p,
            route,
            sig,
            T.ACQUIRE_DIVIDEND,
            p.assetIn,
            p.assetOut,
            budget[p.project][p.assetIn][p.policyVersion]
        );
        budget[p.project][p.assetIn][p.policyVersion] -= r.actualSpent;
        rewardInventory[p.project][p.assetOut] += r.actualReceived;
        emit RewardAcquired(p.project, p.assetOut, r.actualSpent, r.actualReceived);
    }

    function checkpoint(address project) external nonReentrant returns (uint64) {
        if (!registry.isMigrated(project)) revert Unauthorized();
        return _snapshot(project);
    }

    function _snapshot(address project) private returns (uint64 id) {
        if (registry.dividendOf(project) != address(this)) revert Invalid();
        CoinDaysWeights t = weightsOf[project];
        if (t.revenue() != address(this)) revert Invalid();
        address[] memory assets = rewardAssets(project);
        uint256 weight = t.totalWeight();
        if (weight == 0) return t.snapshotCount();
        bool funded;
        for (uint256 i; i < assets.length; ++i) {
            if (rewardInventory[project][assets[i]] != 0) {
                funded = true;
                break;
            }
        }
        if (!funded) return t.snapshotCount();

        (id, weight) = t.snapshot();
        for (uint256 i; i < assets.length; ++i) {
            address asset = assets[i];
            uint256 amount = rewardInventory[project][asset];
            if (amount == 0) continue;
            rewardInventory[project][asset] = 0;
            outstanding[project][asset] += amount;
            distributions[project][asset][id] = Distribution(amount, weight);
            _assetSnapshots[project][asset].push(id);
            emit DividendSnapshot(project, asset, id, amount, weight);
        }
    }

    function claimable(address project, address asset, address account, uint64 maxSnapshots)
        public
        view
        returns (uint256 amount, uint64 end)
    {
        (amount, end,) = claimableWithFraction(project, asset, account, maxSnapshots);
    }

    function _lowerBoundSnapshot(uint64[] storage snaps, uint64 afterId) private view returns (uint256 lo) {
        uint256 hi = snaps.length;
        while (lo < hi) {
            uint256 mid = (lo + hi) >> 1;
            if (snaps[mid] <= afterId) lo = mid + 1;
            else hi = mid;
        }
    }

    function claimableWithFraction(address project, address asset, address account, uint64 maxSnapshots)
        public
        view
        returns (uint256 amount, uint64 end, uint256 fraction)
    {
        if (
            maxSnapshots == 0 || maxSnapshots > 100 || registry.dividendOf(project) != address(this)
                || !_isRewardAsset(project, asset)
        ) revert Invalid();
        CoinDaysWeights t = weightsOf[project];
        uint64 start = lastClaimedSnapshot[project][account][asset];
        uint64 first = t.firstWeightSnapshot(account);
        if (first > start + 1) start = first - 1;
        uint64 snapCount = t.snapshotCount();
        fraction = fractionalCredit[project][account][asset];
        uint64[] storage snaps = _assetSnapshots[project][asset];
        uint256 len = snaps.length;
        uint256 lo = _lowerBoundSnapshot(snaps, start);
        if (lo >= len) {
            end = snapCount > start ? snapCount : start;
            return (0, end, fraction);
        }
        uint256 stop = lo + maxSnapshots;
        if (stop >= len) {
            stop = len;
            end = snapCount;
        } else {
            end = snaps[stop - 1];
        }
        for (uint256 i = lo; i < stop; ++i) {
            uint64 id = snaps[i];
            Distribution memory d = distributions[project][asset][id];
            if (d.totalWeight == 0) continue;
            uint256 weight = t.weightAt(account, id);
            amount += Math.mulDiv(d.amount, weight, d.totalWeight);
            fraction += Math.mulDiv(mulmod(d.amount, weight, d.totalWeight), FRACTION_SCALE, d.totalWeight);
        }
        amount += fraction / FRACTION_SCALE;
        fraction %= FRACTION_SCALE;
    }

    /// @notice Exact current-block estimate for one asset, including fractional carry and a public checkpoint.
    function previewClaim(
        address project,
        address asset,
        address account,
        uint64 maxSnapshots,
        uint256 additionalInventory
    ) external view returns (uint256 amount, uint64 end, bool hasMore) {
        if (account == address(0) || !registry.isMigrated(project)) revert Invalid();
        uint256 fraction;
        (amount, end, fraction) = claimableWithFraction(project, asset, account, maxSnapshots);
        CoinDaysWeights t = weightsOf[project];
        uint64 last = t.snapshotCount();
        uint256 inventory = rewardInventory[project][asset] + additionalInventory;
        uint256 total = t.totalWeight();
        if (inventory != 0 && total != 0) {
            uint64 start = lastClaimedSnapshot[project][account][asset];
            uint64 first = t.firstWeightSnapshot(account);
            if (first > start + 1) start = first - 1;
            uint64[] storage snaps = _assetSnapshots[project][asset];
            uint256 lo = _lowerBoundSnapshot(snaps, start);
            ++last;
            if (snaps.length - lo < maxSnapshots) {
                uint256 weight = t.currentWeight(account);
                amount += Math.mulDiv(inventory, weight, total);
                fraction += Math.mulDiv(mulmod(inventory, weight, total), FRACTION_SCALE, total);
                amount += fraction / FRACTION_SCALE;
                end = last;
            }
        }
        hasMore = end < last;
    }

    function claim(address project, address asset, uint64 maxSnapshots) external nonReentrant returns (uint256 amount) {
        return _claim(project, asset, _revenueSender(), maxSnapshots, false);
    }

    /// @notice Claims holder dividends (USDC only) and deposits them directly into the caller's SequencerVault in a single transaction.
    function claimToVault(address project, address asset, uint64 maxSnapshots)
        external
        nonReentrant
        returns (uint256 amount)
    {
        return _claim(project, asset, _revenueSender(), maxSnapshots, true);
    }

    /// @notice Anyone may relay a fixed account's claim; no caller-selected payout destination.
    function claimFor(address project, address asset, address account, uint64 maxSnapshots)
        external
        nonReentrant
        returns (uint256 amount)
    {
        if (account == address(0)) revert Invalid();
        return _claim(project, asset, account, maxSnapshots, false);
    }

    function _claim(address project, address asset, address caller, uint64 maxSnapshots, bool toVault)
        private
        returns (uint256 amount)
    {
        if (!registry.isMigrated(project) || !_isRewardAsset(project, asset)) revert Unauthorized();
        weightsOf[project].syncAccount(caller);
        _snapshot(project);
        uint64 end;
        uint256 fraction;
        (amount, end, fraction) = claimableWithFraction(project, asset, caller, maxSnapshots);
        lastClaimedSnapshot[project][caller][asset] = end;
        fractionalCredit[project][caller][asset] = fraction;
        if (amount != 0) {
            outstanding[project][asset] -= amount;
            totalClaimed[project][caller][asset] += amount;
            if (toVault) _sendToVault(asset, caller, amount);
            else _send(asset, caller, amount);
        }
        emit DividendClaimed(project, asset, caller, end, amount);
    }
}
