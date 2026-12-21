// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {StrategyRegistry} from "./StrategyRegistry.sol";
import {IRevenueStrategy, IProjectRegistry, RevenueTypes as T} from "./IRevenue.sol";
import {IPancakeV3Factory, IPancakeV3Pool} from "../interfaces/IPancakeV3.sol";

interface IRevenuePoolIdentity {
    function registry() external view returns (address);
    function POOL_KIND() external view returns (bytes32);
}

interface IExternalPair {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function factory() external view returns (address);
}

interface IRegisteredCurve {
    function token() external view returns (address);
    function factory() external view returns (address);
    function pairToken() external view returns (address);
    function graduated() external view returns (bool);
    function readyToGraduate() external view returns (bool);
}

/// @notice Canonical launch identity and append-only fee policies.
contract ProjectRegistry is Ownable2Step, IProjectRegistry {
    error Unauthorized();
    error Invalid();
    error UnknownProject();

    enum PoolKind {
        None,
        V2,
        V3
    }

    struct Project {
        address curve;
        address quote;
        address controller;
        address pendingController;
        address locker;
        address taxProcessor;
        bytes32 poolRef;
        uint64 active;
    }

    address public launchFactory;
    uint64 public immutable periodLength;
    address public platformRecipient;
    address public quoteSigner;
    uint64 public signerEpoch = 1;
    address public distributionReviewer;
    address public feePool;
    StrategyRegistry public strategyRegistry;
    address public executionGuard;
    address public settlementRouter;
    // Trading margin vault (SequencerVault) and settlement asset allowed for direct vault deposits (USDC), used by strategies/dividends/rebates to credit user USDC earnings directly.
    address public sequencerVault;
    address public vaultAsset;
    // Partner channel rebate vault (ChannelRebateVault): escrows CurvePool channel rebates and flushes them to channel payout addresses on each sweep.
    address public channelRebateVault;
    // The router may forward any caller's identity, so replacing it waits ROUTER_CHANGE_DELAY in public
    uint256 public constant ROUTER_CHANGE_DELAY = 3 days;
    address public pendingSettlementRouter;
    uint256 public pendingSettlementRouterAt;

    /// @dev Platform share floor is 20% of every revenue stream.
    uint16 public constant MIN_PLATFORM_BPS = 2000;
    /// @dev LP (OLP_DONATION_V1 / OLP_DONATION_V2) floor: >= 30% on meme fees, >= 50% and largest share on perp fees.
    bytes32 public constant OLP_DONATION_STRATEGY_ID = keccak256("OLP_DONATION_V1");
    bytes32 public constant OLP_DONATION_V2_STRATEGY_ID = keccak256("OLP_DONATION_V2");
    uint16 public constant MIN_MEME_LP_BPS = 3000;
    uint16 public constant MIN_PERP_LP_BPS = 5000;
    uint256 public constant MAX_STRATEGIES = 8;
    uint256 public constant MAX_BATCH_INPUT = uint256(uint128(type(int128).max));

    mapping(address => mapping(address => bool)) public selectedStrategy;
    mapping(address => mapping(address => bytes)) private strategyConfigs;
    mapping(address => address[]) private projectStrategies;
    mapping(address => Project) private projects;
    mapping(address => mapping(uint64 => T.PolicyVersion)) private policies;
    mapping(address => bool) public operators;
    mapping(address => bool) public allowedAssets;
    mapping(address => bool) public allowedAdapters;
    mapping(address => uint256) public maxBatchInput;
    mapping(address => bool) public executionPaused;
    mapping(address => uint64) public registeredAt;
    mapping(address => address) public dividendOf;
    /// @dev Per-market perp fee routers of a project; one project can back up to MAX_PERP_ROUTERS markets.
    uint256 public constant MAX_PERP_ROUTERS = 8;
    mapping(address => address[]) private _perpRouters;
    mapping(address => mapping(address => bool)) public isPerpRouter;
    /// @notice Tokens issued elsewhere and imported with their existing Pancake V2 or V3 pool (no curve, no token tax).
    mapping(address => bool) public isExternal;
    /// @notice DEX pool version bound to each project (V2 for platform launches & V2 imports; V3 for V3 external imports).
    mapping(address => PoolKind) public poolKindOf;
    /// @notice PancakeSwap V3 fee tier (e.g. 100 / 500 / 2500 / 10000) for external V3 projects.
    mapping(address => uint24) public v3FeeOf;

    event ExternalV3PoolBound(address indexed project, address indexed pool, uint24 fee);

    event FeePoolBound(address fee);
    event StrategyRegistryBound(address catalogue);
    event OperatorSet(address indexed account, bool enabled);
    event AssetSet(address indexed asset, bool enabled, uint256 maxBatchInput);
    event AdapterSet(address indexed adapter, bool enabled);
    event QuoteSignerSet(address indexed signer, uint64 epoch);
    event ReviewerSet(address indexed reviewer);
    event PlatformRecipientSet(address indexed recipient);
    event ExecutionPaused(address indexed project, bool paused);
    event ExecutionGuardBound(address indexed guard);
    event SequencerVaultSet(address indexed vault, address indexed asset);
    event ChannelRebateVaultSet(address indexed vault);
    event SettlementRouterSet(address indexed previousRouter, address indexed newRouter);
    event SettlementRouterQueued(address indexed router, uint256 executableAt);
    event PerpRouterBound(address indexed project, address indexed router, uint256 count);
    event ExternalProjectRegistered(address indexed project, address indexed pair, address indexed controller, address quote);

    constructor(
        address governance,
        address factory_,
        address treasury,
        address signer,
        address reviewer,
        uint64 period_
    ) Ownable() {
        if (
            governance == address(0) || treasury == address(0)
                || signer == address(0) || reviewer == address(0) || period_ == 0
        ) revert Invalid();
        launchFactory = factory_;
        platformRecipient = treasury;
        quoteSigner = signer;
        distributionReviewer = reviewer;
        periodLength = period_;
        _transferOwnership(governance);
    }

    function setLaunchFactory(address factory_) external onlyOwner {
        if (launchFactory != address(0) || factory_ == address(0) || factory_.code.length == 0) revert Invalid();
        launchFactory = factory_;
    }

    function bindExecutionGuard(address guard) external onlyOwner {
        if (executionGuard != address(0) || guard.code.length == 0) revert Invalid();
        (bool ok, bytes memory data) = guard.staticcall(abi.encodeWithSignature("registry()"));
        if (!ok || data.length != 32 || abi.decode(data, (address)) != address(this)) revert Invalid();
        executionGuard = guard;
        emit ExecutionGuardBound(guard);
    }

    /// @notice Configures the trading margin vault (SequencerVault) and direct-deposit asset (USDC); pass (address(0), address(0)) to disable direct deposits.
    function setSequencerVault(address vault, address asset) external onlyOwner {
        if (vault == address(0)) {
            if (asset != address(0)) revert Invalid();
            sequencerVault = address(0);
            vaultAsset = address(0);
            emit SequencerVaultSet(address(0), address(0));
            return;
        }
        if (vault.code.length == 0 || asset == address(0) || asset.code.length == 0) revert Invalid();
        sequencerVault = vault;
        vaultAsset = asset;
        emit SequencerVaultSet(vault, asset);
    }

    function setChannelRebateVault(address vault) external onlyOwner {
        if (vault != address(0) && vault.code.length == 0) revert Invalid();
        channelRebateVault = vault;
        emit ChannelRebateVaultSet(vault);
    }

    function bindFeePool(address fee) external onlyOwner {
        if (feePool != address(0) || fee.code.length == 0) revert Invalid();
        _checkPool(fee, keccak256("MEMEPERP_FEE_POOL"));
        feePool = fee;
        emit FeePoolBound(fee);
    }

    function bindStrategyRegistry(StrategyRegistry catalogue) external onlyOwner {
        if (address(strategyRegistry) != address(0) || address(catalogue).code.length == 0
            || catalogue.projectRegistry() != address(this)) revert Invalid();
        strategyRegistry = catalogue;
        emit StrategyRegistryBound(address(catalogue));
    }

    /// @notice The first router is set at once; a replacement is queued and applied by applySettlementRouter after
    /// ROUTER_CHANGE_DELAY. address(0) cancels a queued replacement.
    function setSettlementRouter(address router) external onlyOwner {
        if (settlementRouter == address(0)) {
            _setSettlementRouter(router);
            return;
        }
        if (router != address(0) && router.code.length == 0) revert Invalid();
        pendingSettlementRouter = router;
        pendingSettlementRouterAt = router == address(0) ? 0 : block.timestamp + ROUTER_CHANGE_DELAY;
        emit SettlementRouterQueued(router, pendingSettlementRouterAt);
    }

    function applySettlementRouter() external onlyOwner {
        address router = pendingSettlementRouter;
        if (router == address(0) || block.timestamp < pendingSettlementRouterAt) revert Invalid();
        delete pendingSettlementRouter;
        delete pendingSettlementRouterAt;
        _setSettlementRouter(router);
    }

    function _setSettlementRouter(address router) private {
        if (router.code.length == 0) revert Invalid();
        (bool ok, bytes memory data) = router.staticcall(abi.encodeWithSignature("registry()"));
        if (!ok || data.length != 32 || abi.decode(data, (address)) != address(this)) revert Invalid();
        address previous = settlementRouter;
        settlementRouter = router;
        emit SettlementRouterSet(previous, router);
    }

    function strategyConfig(address project, address module) external view returns (bytes memory) {
        if (!selectedStrategy[project][module]) revert Invalid();
        return strategyConfigs[project][module];
    }

    function strategiesOf(address project) external view returns (address[] memory) {
        _project(project);
        return projectStrategies[project];
    }

    /// @notice Generic extension factories; launch contracts know no strategy implementation.
    function tokenObserverFactoriesOf(address project) external view returns (address[] memory result) {
        _project(project);
        address[] storage modules = projectStrategies[project];
        uint256 count;
        for (uint256 i; i < modules.length; ++i) {
            if (strategyRegistry.tokenObserverFactory(modules[i])) ++count;
        }
        result = new address[](count);
        uint256 next;
        for (uint256 i; i < modules.length; ++i) {
            if (strategyRegistry.tokenObserverFactory(modules[i])) result[next++] = modules[i];
        }
    }

    /// @notice Set only after the canonical graduation pair has been seeded and its LP locked.
    function isMigrated(address project) public view returns (bool) {
        Project storage p = projects[project];
        return p.active != 0 && p.poolRef != bytes32(0) && (p.locker != address(0) || isExternal[project]);
    }

    function canExecuteStrategy(address project, address module) public view returns (bool) {
        return isMigrated(project) && selectedStrategy[project][module] && !executionPaused[project]
            && strategyRegistry.executable(module);
    }

    function canSwap(address project, address caller) external view returns (bool) {
        return projects[project].active != 0 && !executionPaused[project]
            && (caller == feePool || canExecuteStrategy(project, caller));
    }

    function _checkPool(address pool, bytes32 kind) private view {
        if (IRevenuePoolIdentity(pool).registry() != address(this)
            || IRevenuePoolIdentity(pool).POOL_KIND() != kind) revert Invalid();
    }

    function setOperator(address account, bool enabled) external onlyOwner {
        if (account == address(0)) revert Invalid();
        operators[account] = enabled;
        emit OperatorSet(account, enabled);
    }

    function setAsset(address asset, bool enabled, uint256 cap) external onlyOwner {
        if (enabled) {
            if (cap == 0 || cap > MAX_BATCH_INPUT || (asset != address(0) && asset.code.length == 0)) revert Invalid();
        }
        allowedAssets[asset] = enabled;
        maxBatchInput[asset] = cap;
        emit AssetSet(asset, enabled, cap);
    }

    function setAdapter(address adapter, bool enabled) external onlyOwner {
        if (enabled && adapter.code.length == 0) revert Invalid();
        allowedAdapters[adapter] = enabled;
        emit AdapterSet(adapter, enabled);
    }

    function setQuoteSigner(address signer) external onlyOwner {
        if (signer == address(0)) revert Invalid();
        quoteSigner = signer;
        ++signerEpoch;
        emit QuoteSignerSet(signer, signerEpoch);
    }

    function setReviewer(address reviewer) external onlyOwner {
        if (reviewer == address(0)) revert Invalid();
        distributionReviewer = reviewer;
        emit ReviewerSet(reviewer);
    }

    function setPlatformRecipient(address recipient) external onlyOwner {
        if (recipient == address(0)) revert Invalid();
        platformRecipient = recipient;
        emit PlatformRecipientSet(recipient);
    }

    function setExecutionPaused(address project, bool paused) external onlyOwner {
        _project(project);
        executionPaused[project] = paused;
        emit ExecutionPaused(project, paused);
    }

    function registerProject(address project, address curve, address controller, T.Policy calldata initialPolicy)
        external
    {
        if (msg.sender != launchFactory) revert Unauthorized();
        if (
            feePool == address(0) || project.code.length == 0 || curve.code.length == 0
                || controller == address(0) || projects[project].active != 0
        ) revert Invalid();
        if (IRegisteredCurve(curve).token() != project || IRegisteredCurve(curve).factory() != launchFactory) {
            revert Invalid();
        }
        address quote = IRegisteredCurve(curve).pairToken();
        if (quote == project || !allowedAssets[quote]) revert Invalid();
        _validateAndStore(initialPolicy, project, quote);
        projects[project] = Project(curve, quote, controller, address(0), address(0), address(0), 0, 1);
        _lockPolicy(project, initialPolicy);
        emit ProjectRegistered(project, curve, controller);
    }

    /// @notice Imports a token that already trades on a Pancake V2 pair. The pair is the project's pool from day one,
    /// so revenue is distributed to strategies immediately; there is no curve, tax processor or locker.
    /// Strategies that need token transfer hooks (coin-days observers) cannot be selected.
    function registerExternalProject(
        address project,
        address pair,
        address v2Factory,
        address controller,
        T.Policy calldata initialPolicy
    ) external {
        if (msg.sender != launchFactory) revert Unauthorized();
        if (
            feePool == address(0) || project.code.length == 0 || pair.code.length == 0 || controller == address(0)
                || projects[project].active != 0 || IExternalPair(pair).factory() != v2Factory
        ) revert Invalid();
        address t0 = IExternalPair(pair).token0();
        address t1 = IExternalPair(pair).token1();
        address quote = t0 == project ? t1 : t1 == project ? t0 : address(0);
        if (quote == address(0) || !allowedAssets[quote]) revert Invalid();
        _validateAndStore(initialPolicy, project, quote);
        address[] storage modules = projectStrategies[project];
        for (uint256 i; i < modules.length; ++i) {
            if (strategyRegistry.tokenObserverFactory(modules[i])) revert Invalid();
        }
        projects[project] =
            Project(address(0), quote, controller, address(0), address(0), address(0), bytes32(uint256(uint160(pair))), 1);
        isExternal[project] = true;
        poolKindOf[project] = PoolKind.V2;
        _lockPolicy(project, initialPolicy);
        emit ExternalProjectRegistered(project, pair, controller, quote);
        emit PoolBound(project, bytes32(uint256(uint160(pair))), address(0));
    }

    /// @notice Imports a token that already trades on a Pancake V3 pool.
    /// The pool must come from `v3Factory`, be initialized (`sqrtPriceX96 > 0`), and have active liquidity (`liquidity > 0`).
    function registerExternalProjectV3(
        address project,
        address pool,
        address v3Factory,
        address controller,
        T.Policy calldata initialPolicy
    ) external {
        if (msg.sender != launchFactory) revert Unauthorized();
        if (
            feePool == address(0) || project.code.length == 0 || pool.code.length == 0 || v3Factory.code.length == 0
                || controller == address(0) || projects[project].active != 0
                || IPancakeV3Pool(pool).factory() != v3Factory
        ) revert Invalid();
        address t0 = IPancakeV3Pool(pool).token0();
        address t1 = IPancakeV3Pool(pool).token1();
        uint24 fee = IPancakeV3Pool(pool).fee();
        if (IPancakeV3Factory(v3Factory).getPool(t0, t1, fee) != pool) revert Invalid();
        address quote = t0 == project ? t1 : t1 == project ? t0 : address(0);
        if (quote == address(0) || !allowedAssets[quote]) revert Invalid();
        (uint160 sqrtPriceX96,,,,,,) = IPancakeV3Pool(pool).slot0();
        if (sqrtPriceX96 == 0 || IPancakeV3Pool(pool).liquidity() == 0) revert Invalid();
        _validateAndStore(initialPolicy, project, quote);
        address[] storage modules = projectStrategies[project];
        for (uint256 i; i < modules.length; ++i) {
            if (strategyRegistry.tokenObserverFactory(modules[i])) revert Invalid();
        }
        projects[project] =
            Project(address(0), quote, controller, address(0), address(0), address(0), bytes32(uint256(uint160(pool))), 1);
        isExternal[project] = true;
        poolKindOf[project] = PoolKind.V3;
        v3FeeOf[project] = fee;
        _lockPolicy(project, initialPolicy);
        emit ExternalProjectRegistered(project, pool, controller, quote);
        emit PoolBound(project, bytes32(uint256(uint160(pool))), address(0));
        emit ExternalV3PoolBound(project, pool, fee);
    }

    function _lockPolicy(address project, T.Policy calldata initialPolicy) private {
        registeredAt[project] = uint64(block.timestamp);
        T.PolicyVersion storage pv = policies[project][1];
        pv.effectiveAt = uint64(block.timestamp);
        pv.platformRecipient = platformRecipient;
        pv.platformBps = initialPolicy.platformBps;
        pv.policy.platformBps = initialPolicy.platformBps;
        for (uint256 i; i < initialPolicy.strategies.length; ++i) {
            pv.policy.strategies.push(initialPolicy.strategies[i]);
        }
        emit PolicyLocked(project, 1, keccak256(abi.encode(initialPolicy, platformRecipient, initialPolicy.platformBps)));
    }

    function bindGraduatedPool(address project, bytes32 poolRef, address locker) external {
        if (msg.sender != launchFactory) revert Unauthorized();
        Project storage p = _project(project);
        if (p.locker != address(0) || locker.code.length == 0 || poolRef == 0 || !IRegisteredCurve(p.curve).graduated()) {
            revert Invalid();
        }
        p.locker = locker;
        p.poolRef = poolRef;
        emit PoolBound(project, poolRef, locker);
    }

    function bindTaxProcessor(address project, address taxProcessor) external {
        if (msg.sender != launchFactory) revert Unauthorized();
        Project storage p = _project(project);
        if (p.taxProcessor != address(0) || taxProcessor.code.length == 0) revert Invalid();
        p.taxProcessor = taxProcessor;
    }

    /// @notice Adds a per-market perp-fee router as a fee source of the project (one per perp market).
    function bindPerpRouter(address project, address router) external {
        if (msg.sender != launchFactory) revert Unauthorized();
        _project(project);
        address[] storage list = _perpRouters[project];
        if (isPerpRouter[project][router] || router.code.length == 0 || list.length >= MAX_PERP_ROUTERS) revert Invalid();
        isPerpRouter[project][router] = true;
        list.push(router);
        emit PerpRouterBound(project, router, list.length);
    }

    function perpRoutersOf(address project) external view returns (address[] memory) {
        return _perpRouters[project];
    }

    /// @notice First (primary market) perp router; kept for single-market integrations.
    function perpRouterOf(address project) external view returns (address) {
        address[] storage list = _perpRouters[project];
        return list.length == 0 ? address(0) : list[0];
    }

    function proposeController(address project, address nextController) external {
        Project storage p = _project(project);
        if (msg.sender != p.controller) revert Unauthorized();
        if (nextController == address(0)) revert Invalid();
        p.pendingController = nextController;
        emit ControllerTransferProposed(project, nextController);
    }

    function acceptController(address project) external {
        Project storage p = _project(project);
        if (msg.sender != p.pendingController) revert Unauthorized();
        address prev = p.controller;
        p.controller = msg.sender;
        p.pendingController = address(0);
        emit ControllerTransferred(project, prev, msg.sender);
    }

    function currentVersion(address project) public view returns (uint64) {
        _project(project);
        return 1;
    }

    function policyAt(address project, uint64 v) external view returns (T.PolicyVersion memory) {
        _project(project);
        if (v != 1) revert Invalid();
        return policies[project][v];
    }

    function controllerOf(address project) external view returns (address) {
        return _project(project).controller;
    }

    function canExecute(address project, address caller) external view returns (bool) {
        return projects[project].active != 0 && (operators[caller] || projects[project].controller == caller);
    }

    function isFeeSource(address project, address source) external view returns (bool) {
        Project storage p = projects[project];
        return p.active != 0 && source != address(0)
            && (source == p.curve || source == p.locker || source == p.taxProcessor
                || isPerpRouter[project][source]);
    }

    function quoteAsset(address project) external view returns (address) {
        return _project(project).quote;
    }

    function curveOf(address project) external view returns (address) {
        return _project(project).curve;
    }

    function poolOf(address project) external view returns (bytes32, address) {
        Project storage p = _project(project);
        return (p.poolRef, p.locker);
    }

    function isTrading(address project) external view returns (bool) {
        Project storage p = _project(project);
        if (p.locker != address(0) || isExternal[project]) return true;
        return !IRegisteredCurve(p.curve).graduated() && !IRegisteredCurve(p.curve).readyToGraduate();
    }

    function _project(address project) private view returns (Project storage p) {
        p = projects[project];
        if (p.active == 0) revert UnknownProject();
    }

    function _validateAndStore(T.Policy calldata policy, address project, address quote) private {
        uint256 count = policy.strategies.length;
        if (policy.platformBps < MIN_PLATFORM_BPS || policy.platformBps > 10_000) revert Invalid();
        if (policy.platformBps == 10_000) {
            if (count != 0) revert Invalid();
            return;
        }
        if (address(strategyRegistry) == address(0) || count == 0 || count > MAX_STRATEGIES) revert Invalid();
        uint256 total;
        uint256 perpTotal;
        uint16 olpWeightBps;
        uint16 olpPerpWeightBps;
        uint16 maxOtherPerpWeightBps;
        bool hasOlpStrategy;
        for (uint256 i; i < count; ++i) {
            T.StrategyAllocation calldata item = policy.strategies[i];
            address module = strategyRegistry.resolveForLaunch(item.strategyId);
            if (
                (item.weightBps == 0 && item.perpWeightBps == 0) || item.config.length > 2048
                    || selectedStrategy[project][module]
            ) revert Invalid();
            IRevenueStrategy(module).validateConfig(project, quote, item.config);
            if (strategyRegistry.dividendStrategy(module)) {
                if (dividendOf[project] != address(0)) revert Invalid();
                dividendOf[project] = module;
            }
            selectedStrategy[project][module] = true;
            strategyConfigs[project][module] = item.config;
            projectStrategies[project].push(module);
            if (item.strategyId == OLP_DONATION_STRATEGY_ID || item.strategyId == OLP_DONATION_V2_STRATEGY_ID) {
                if (hasOlpStrategy) revert Invalid();
                hasOlpStrategy = true;
                olpWeightBps = item.weightBps;
                olpPerpWeightBps = item.perpWeightBps;
            } else if (item.perpWeightBps > maxOtherPerpWeightBps) {
                maxOtherPerpWeightBps = item.perpWeightBps;
            }
            total += item.weightBps;
            perpTotal += item.perpWeightBps;
        }
        if (total != 10_000 || perpTotal != 10_000) revert Invalid();
        (address olpImplV1,,,) = strategyRegistry.strategies(OLP_DONATION_STRATEGY_ID);
        (address olpImplV2,,,) = strategyRegistry.strategies(OLP_DONATION_V2_STRATEGY_ID);
        if (olpImplV1 != address(0) || olpImplV2 != address(0)) {
            if (
                olpWeightBps < MIN_MEME_LP_BPS || olpPerpWeightBps < MIN_PERP_LP_BPS
                    || olpPerpWeightBps < maxOtherPerpWeightBps
            ) revert Invalid();
        }
    }
}
