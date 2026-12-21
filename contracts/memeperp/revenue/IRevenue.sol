// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Revenue system ABI. project = registered meme token address.
library RevenueTypes {
    uint8 internal constant NORMALIZE_FEES = 0;
    uint8 internal constant BUYBACK = 1;
    uint8 internal constant ACQUIRE_DIVIDEND = 2;
    uint8 internal constant DONATE_LP = 3;

    /// @dev Two independent fee streams share one strategy list. weightBps splits the meme stream
    /// (curve / tax / LP-locker fees), perpWeightBps splits the perp stream (PerpFeeRouter USDC).
    /// Each stream's weights sum to 10_000; a strategy may be zero in one stream but not in both.
    struct StrategyAllocation {
        bytes32 strategyId;
        uint16 weightBps;
        uint16 perpWeightBps;
        bytes config;
    }

    struct Policy {
        uint16 platformBps;
        StrategyAllocation[] strategies;
    }

    struct PolicyVersion {
        Policy policy;
        uint64 effectiveAt;
        address platformRecipient;
        uint16 platformBps;
    }

    /// @dev EIP-712 domain also binds chainId and the executing pool address.
    struct ExecutionPlan {
        address project;
        uint64 policyVersion;
        uint8 purpose;
        address adapter;
        bytes32 routeHash;
        address assetIn;
        address assetOut;
        uint256 maxAmountIn;
        uint256 minAmountOut;
        uint64 deadline;
        uint256 nonce;
        uint64 signerEpoch;
    }

    struct ExecutionResult {
        uint256 actualSpent;
        uint256 actualReceived;
    }
}

interface IProjectRegistry {
    event ProjectRegistered(address indexed project, address indexed curve, address indexed controller);
    event PolicyLocked(address indexed project, uint64 indexed version, bytes32 policyHash);
    event ControllerTransferProposed(address indexed project, address indexed nextController);
    event ControllerTransferred(address indexed project, address previousController, address nextController);
    event PoolBound(address indexed project, bytes32 indexed poolRef, address indexed locker);

    function registerProject(
        address project,
        address curve,
        address controller,
        RevenueTypes.Policy calldata initialPolicy
    ) external;

    function bindGraduatedPool(address project, bytes32 poolRef, address locker) external;
    function bindTaxProcessor(address project, address taxProcessor) external;
    function bindPerpRouter(address project, address router) external;
    function registerExternalProject(
        address project,
        address pair,
        address v2Factory,
        address controller,
        RevenueTypes.Policy calldata initialPolicy
    ) external;
    function setLaunchFactory(address factory_) external;
    function proposeController(address project, address nextController) external;
    function acceptController(address project) external;
    function currentVersion(address project) external view returns (uint64);
    function policyAt(address project, uint64 version) external view returns (RevenueTypes.PolicyVersion memory);
    function controllerOf(address project) external view returns (address);
    function canExecute(address project, address caller) external view returns (bool);
    function isFeeSource(address project, address source) external view returns (bool);
    function isMigrated(address project) external view returns (bool);
    function quoteAsset(address project) external view returns (address);
    function curveOf(address project) external view returns (address);
    function poolOf(address project) external view returns (bytes32, address);
    function canExecuteStrategy(address project, address module) external view returns (bool);
    function canSwap(address project, address caller) external view returns (bool);
    function isTrading(address project) external view returns (bool);
    function strategyConfig(address project, address module) external view returns (bytes memory);
    function strategiesOf(address project) external view returns (address[] memory);
    function dividendOf(address project) external view returns (address);
    function allowedAssets(address asset) external view returns (bool);
    function allowedAdapters(address adapter) external view returns (bool);
    function maxBatchInput(address asset) external view returns (uint256);
    function executionPaused(address project) external view returns (bool);
    function signerEpoch() external view returns (uint64);
    function quoteSigner() external view returns (address);
    function feePool() external view returns (address);
    function settlementRouter() external view returns (address);
    function executionGuard() external view returns (address);
    function sequencerVault() external view returns (address);
    function vaultAsset() external view returns (address);
    function tokenObserverFactoriesOf(address project) external view returns (address[] memory);
}

interface IFeePool {
    event FeesCredited(address indexed project, address indexed asset, uint64 indexed version, address source, uint256 amount);
    event FeesDistributed(
        address indexed project,
        address indexed asset,
        uint64 indexed version,
        uint256 gross,
        uint256 platformAmount,
        uint256 strategyAmount,
        uint256 roundingReserve
    );
    event StrategyBudgetAllocated(address indexed project, address indexed strategy, address indexed asset, uint256 amount);
    event StrategyBudgetClaimed(address indexed project, address indexed strategy, address indexed asset, uint256 amount);
    event IncomeClaimed(address indexed recipient, address indexed asset, uint256 amount);
    event FeesNormalized(
        address indexed project, uint64 indexed version, address assetIn, address assetOut, uint256 spent, uint256 received
    );

    function creditFees(address project, address asset, uint64 version, uint256 amount) external payable;
    function distribute(address project, address quoteAsset, uint64 version) external;
    function normalizeFees(RevenueTypes.ExecutionPlan calldata plan, bytes calldata route, bytes calldata signature)
        external
        returns (RevenueTypes.ExecutionResult memory);
    function claimStrategyBudget(address project, address asset, uint64 version) external returns (uint256);
    function claimIncome(address asset) external returns (uint256);
    function pendingFees(address project, address asset, uint64 version) external view returns (uint256);
    function pendingPerpFees(address project, address asset, uint64 version) external view returns (uint256);
    function claimableIncome(address recipient, address asset) external view returns (uint256);
}

interface ICappedBuyback {
    event BudgetReceived(address indexed project, address indexed asset, uint64 indexed version, uint256 amount);
    event BuybackExecuted(address indexed project, uint64 indexed version, uint256 indexed nonce, uint256 spent, uint256 burned);

    function collectBudget(address project, address asset, uint64 version) external returns (uint256 amount);
    function executeBuyback(RevenueTypes.ExecutionPlan calldata plan, bytes calldata route, bytes calldata signature)
        external
        returns (RevenueTypes.ExecutionResult memory);
    function budget(address project, address asset, uint64 version) external view returns (uint256);
}

interface ICoinDaysDividend {
    function collectBudget(address project, address asset, uint64 version) external returns (uint256);
    function acquireReward(RevenueTypes.ExecutionPlan calldata plan, bytes calldata route, bytes calldata signature)
        external
        returns (RevenueTypes.ExecutionResult memory);
    function checkpoint(address project) external returns (uint64);
    function claim(address project, address asset, uint64 maxSnapshots) external returns (uint256);
    function claimFor(address project, address asset, address account, uint64 maxSnapshots)
        external
        returns (uint256);
    function claimable(address project, address asset, address account, uint64 maxSnapshots)
        external
        view
        returns (uint256, uint64);
}

interface ISwapAdapter {
    function execute(
        address project,
        address assetIn,
        address assetOut,
        uint256 maxAmountIn,
        uint256 minAmountOut,
        bytes calldata route
    ) external payable returns (RevenueTypes.ExecutionResult memory);
}

interface IRevenueStrategy {
    function registry() external view returns (address);
    function validateConfig(address project, address quote, bytes calldata config) external view;
    function collectBudget(address project, address asset, uint64 version) external returns (uint256 amount);
}

/// @notice Fee source integrated into a curve or shared hook.
interface IRevenueSource {
    function accruedRevenue(address project, address asset, uint64 version) external view returns (uint256);
    function sweepRevenue(address project, address asset, uint64 version) external;
}
