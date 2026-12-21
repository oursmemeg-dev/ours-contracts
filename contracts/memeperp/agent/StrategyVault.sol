// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface IDataStoreReader {
    function getBytes32Count(bytes32 setKey) external view returns (uint256);
}

interface ISequencerVault {
    function balanceOf(address account, address token) external view returns (uint256);
    function freezes(address account) external view returns (uint32 count, uint64 until);
    function depositFor(address token, uint256 amount, address account) external;
    function requestWithdrawal(address token, uint256 amount) external;
    function cancelWithdrawal(address token) external;
    function executeWithdrawal(address token, address receiver) external returns (uint256 amount);
    function withdrawWithSignature(
        address token,
        uint256 amount,
        address receiver,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) external;
}

interface ITradingSessionRegistry {
    function authorize(address session, uint64 expiresAt) external;
    function revoke(address session) external;
    function revokeAll() external;
}

/// @notice EIP-1167 cloneable AI Agent Strategy Vault with High-Water Mark performance fee,
/// 5% manager skin-in-the-game invariant, flat-book NAV guard + asynchronous epoch redeem queue,
/// and non-custodial SequencerVault + TradingSessionRegistry trading integration.
contract StrategyVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    error AlreadyInitialized();
    error Unauthorized();
    error InvalidParams();
    error ZeroAmount();
    error ZeroShares();
    error VaultPaused();
    error VaultNotFlatUseQueue();
    error MaxTvlExceeded();
    error ManagerSkinInTheGameViolation();
    error SharesLocked(uint64 unlockAt);
    error InsufficientShares();
    error InsufficientIdleLiquidity(uint256 needed, uint256 available);
    error InvalidRedeemRequest();
    error DependencyNotConfigured();

    uint256 public constant BPS = 10_000;
    uint16 public constant MAX_PERFORMANCE_FEE_BPS = 2_000; // 20%
    uint16 public constant MIN_MANAGER_SHARE_BPS = 500; // 5%
    uint256 public constant DEAD_SHARES = 1_000;

    // Exact DataStore set keys matching contracts/data/Keys.sol
    bytes32 private constant ACCOUNT_POSITION_LIST = keccak256(abi.encode("ACCOUNT_POSITION_LIST"));
    bytes32 private constant ACCOUNT_ORDER_LIST = keccak256(abi.encode("ACCOUNT_ORDER_LIST"));

    enum RequestStatus {
        None,
        Pending,
        Processed,
        Cancelled
    }

    struct RedeemRequest {
        address owner;
        uint256 shares;
        uint64 createdAt;
        RequestStatus status;
    }

    struct InitParams {
        address factory;
        address manager;
        address usdc;
        uint8 usdcDecimals;
        address sequencerVault;
        address sessionRegistry;
        address dataStore;
        string name;
        string symbol;
        string agentSlug;
        uint16 performanceFeeBps;
        uint32 lockupSeconds;
        uint256 maxTvlUsdc;
        uint256 initialDepositUsdc;
        address initialSessionKey;
        uint64 sessionExpiresAt;
    }

    bool private _initialized;

    address public factory;
    address public manager;
    address public usdc;
    uint8 public usdcDecimals;
    address public sequencerVault;
    address public sessionRegistry;
    address public dataStore;

    string public name;
    string public symbol;
    string public agentSlug;

    uint16 public performanceFeeBps;
    uint32 public lockupSeconds;
    uint256 public maxTvlUsdc;
    bool public paused;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => uint64) public unlockAt;
    uint256 public highWaterMarkPps;

    uint256 public pendingRedeemShares;
    uint256 public nextRedeemRequestIndex;
    RedeemRequest[] private _redeemRequests;

    event Deposited(
        address indexed caller,
        address indexed receiver,
        uint256 usdcAmount,
        uint256 sharesMinted,
        uint256 pricePerShareE18
    );
    event Redeemed(
        address indexed owner,
        address indexed receiver,
        uint256 sharesBurned,
        uint256 usdcOut,
        uint256 pricePerShareE18
    );
    event PerformanceFeeCrystallized(
        address indexed manager,
        uint256 feeAssets,
        uint256 feeShares,
        uint256 preFeePpsE18,
        uint256 newHighWaterMarkPpsE18
    );
    event RedeemRequested(uint256 indexed requestId, address indexed owner, uint256 shares);
    event RedeemRequestCancelled(uint256 indexed requestId, address indexed owner, uint256 shares);
    event RedeemRequestProcessed(uint256 indexed requestId, address indexed owner, uint256 shares, uint256 usdcOut);
    event SessionAuthorizedByVault(address indexed sessionKey, uint64 expiresAt);
    event AllSessionsRevokedByVault();
    event SequencerVaultFunded(uint256 usdcAmount);
    event SequencerWithdrawalRequested(uint256 usdcAmount);
    event SequencerWithdrawalExecuted(uint256 usdcAmount);
    event PausedSet(bool paused);

    modifier onlyManager() {
        if (msg.sender != manager) revert Unauthorized();
        _;
    }

    constructor() {
        // Lock the implementation contract permanently
        _initialized = true;
    }

    function initialize(InitParams calldata p) external {
        if (_initialized) revert AlreadyInitialized();
        if (
            p.factory == address(0) ||
            p.manager == address(0) ||
            p.usdc == address(0) ||
            p.performanceFeeBps > MAX_PERFORMANCE_FEE_BPS ||
            p.initialDepositUsdc <= DEAD_SHARES
        ) {
            revert InvalidParams();
        }
        if (p.maxTvlUsdc > 0 && p.initialDepositUsdc > p.maxTvlUsdc) revert MaxTvlExceeded();
        if (IERC20(p.usdc).balanceOf(address(this)) < p.initialDepositUsdc) revert InvalidParams();

        _initialized = true;

        factory = p.factory;
        manager = p.manager;
        usdc = p.usdc;
        usdcDecimals = p.usdcDecimals;
        sequencerVault = p.sequencerVault;
        sessionRegistry = p.sessionRegistry;
        dataStore = p.dataStore;

        name = p.name;
        symbol = p.symbol;
        agentSlug = p.agentSlug;
        performanceFeeBps = p.performanceFeeBps;
        lockupSeconds = p.lockupSeconds;
        maxTvlUsdc = p.maxTvlUsdc;
        highWaterMarkPps = 1e18;

        // Burn DEAD_SHARES to address(0) to prevent ERC-4626 share inflation attacks while keeping initial PPS = 1e18
        uint256 managerInitialShares = p.initialDepositUsdc - DEAD_SHARES;
        balanceOf[address(0)] = DEAD_SHARES;
        balanceOf[p.manager] = managerInitialShares;
        totalSupply = p.initialDepositUsdc;
        unlockAt[p.manager] = uint64(block.timestamp + p.lockupSeconds);

        emit Deposited(p.manager, p.manager, p.initialDepositUsdc, managerInitialShares, 1e18);

        if (p.initialSessionKey != address(0)) {
            if (p.sessionRegistry == address(0)) revert DependencyNotConfigured();
            ITradingSessionRegistry(p.sessionRegistry).authorize(p.initialSessionKey, p.sessionExpiresAt);
            emit SessionAuthorizedByVault(p.initialSessionKey, p.sessionExpiresAt);
        }
    }

    function decimals() external view returns (uint8) {
        return usdcDecimals;
    }

    // -------------------------------------------------------------------------
    // Accounting & Flat-Book Invariants
    // -------------------------------------------------------------------------

    function isFlat() public view returns (bool) {
        if (_isSequencerFrozen()) return false;
        if (dataStore == address(0)) return true;
        bytes32 posListKey = keccak256(abi.encode(ACCOUNT_POSITION_LIST, address(this)));
        bytes32 ordListKey = keccak256(abi.encode(ACCOUNT_ORDER_LIST, address(this)));
        return (
            IDataStoreReader(dataStore).getBytes32Count(posListKey) == 0 &&
            IDataStoreReader(dataStore).getBytes32Count(ordListKey) == 0
        );
    }

    function _isSequencerFrozen() internal view returns (bool) {
        if (sequencerVault == address(0)) return false;
        (, uint64 until) = ISequencerVault(sequencerVault).freezes(address(this));
        return until > block.timestamp;
    }

    function idleAssets() public view returns (uint256) {
        return IERC20(usdc).balanceOf(address(this));
    }

    function sequencerAssets() public view returns (uint256) {
        if (sequencerVault == address(0)) return 0;
        return ISequencerVault(sequencerVault).balanceOf(address(this), usdc);
    }

    function totalAssets() public view returns (uint256) {
        return idleAssets() + sequencerAssets();
    }

    function pricePerShareE18() public view returns (uint256) {
        return totalSupply == 0 ? 1e18 : Math.mulDiv(totalAssets(), 1e18, totalSupply);
    }

    function crystallizePerformanceFee() external nonReentrant {
        _crystallizePerformanceFee();
    }

    function _crystallizePerformanceFee() internal {
        if (!isFlat() || totalSupply == 0 || performanceFeeBps == 0) return;

        uint256 pps = pricePerShareE18();
        if (pps <= highWaterMarkPps) return;

        uint256 profitPerShare = pps - highWaterMarkPps;
        uint256 totalProfitAssets = Math.mulDiv(profitPerShare, totalSupply, 1e18);
        uint256 feeAssets = Math.mulDiv(totalProfitAssets, performanceFeeBps, BPS);
        uint256 assets = totalAssets();

        if (feeAssets == 0 || assets <= feeAssets) return;

        uint256 feeShares = Math.mulDiv(feeAssets, totalSupply, assets - feeAssets);
        if (feeShares == 0) return;

        balanceOf[manager] += feeShares;
        totalSupply += feeShares;

        uint256 postFeePps = pricePerShareE18();
        highWaterMarkPps = postFeePps > highWaterMarkPps ? postFeePps : pps;

        emit PerformanceFeeCrystallized(manager, feeAssets, feeShares, pps, highWaterMarkPps);
    }

    // -------------------------------------------------------------------------
    // Instant Flat-Mode Deposits & Redemptions
    // -------------------------------------------------------------------------

    function deposit(uint256 usdcAmount, address receiver) external nonReentrant returns (uint256 shares) {
        if (paused) revert VaultPaused();
        if (!isFlat()) revert VaultNotFlatUseQueue();
        if (usdcAmount == 0) revert ZeroAmount();
        if (receiver == address(0)) revert InvalidParams();

        _crystallizePerformanceFee();

        uint256 assetsBefore = totalAssets();
        uint256 balBefore = IERC20(usdc).balanceOf(address(this));
        IERC20(usdc).safeTransferFrom(msg.sender, address(this), usdcAmount);
        uint256 received = IERC20(usdc).balanceOf(address(this)) - balBefore;
        if (received == 0) revert ZeroAmount();

        if (maxTvlUsdc > 0 && assetsBefore + received > maxTvlUsdc) revert MaxTvlExceeded();

        shares = (totalSupply == 0 || assetsBefore == 0)
            ? received
            : Math.mulDiv(received, totalSupply, assetsBefore);
        if (shares == 0) revert ZeroShares();

        balanceOf[receiver] += shares;
        totalSupply += shares;
        unlockAt[receiver] = uint64(block.timestamp + lockupSeconds);

        // Manager Skin-in-the-Game (>= 5% of vault supply), counting the DEAD_SHARES seeded by manager at creation
        if (receiver != manager) {
            if ((balanceOf[manager] + DEAD_SHARES) * BPS < totalSupply * MIN_MANAGER_SHARE_BPS) {
                revert ManagerSkinInTheGameViolation();
            }
        }

        emit Deposited(msg.sender, receiver, received, shares, pricePerShareE18());
    }

    function redeem(uint256 shares, address receiver) external nonReentrant returns (uint256 usdcOut) {
        if (receiver == address(0)) revert InvalidParams();
        if (shares == 0) revert ZeroShares();
        if (block.timestamp < unlockAt[msg.sender]) revert SharesLocked(unlockAt[msg.sender]);
        if (balanceOf[msg.sender] < shares) revert InsufficientShares();
        if (!isFlat()) revert VaultNotFlatUseQueue();

        _crystallizePerformanceFee();

        if (msg.sender == manager) {
            _checkManagerExitInvariant(balanceOf[manager] - shares, totalSupply - shares);
        }

        usdcOut = Math.mulDiv(shares, totalAssets(), totalSupply);
        uint256 idle = IERC20(usdc).balanceOf(address(this));
        if (idle < usdcOut) revert InsufficientIdleLiquidity(usdcOut, idle);

        balanceOf[msg.sender] -= shares;
        totalSupply -= shares;

        if (usdcOut > 0) {
            IERC20(usdc).safeTransfer(receiver, usdcOut);
        }

        emit Redeemed(msg.sender, receiver, shares, usdcOut, pricePerShareE18());
    }

    function _checkManagerExitInvariant(uint256 remainingManagerShares, uint256 remainingTotalSupply) internal pure {
        // Unless everyone else already exited (only DEAD_SHARES remain), manager must keep >= 5% skin-in-the-game
        if (remainingTotalSupply > DEAD_SHARES) {
            if ((remainingManagerShares + DEAD_SHARES) * BPS < remainingTotalSupply * MIN_MANAGER_SHARE_BPS) {
                revert ManagerSkinInTheGameViolation();
            }
        }
    }

    // -------------------------------------------------------------------------
    // Asynchronous Epoch Queue for Mid-Position Followers
    // -------------------------------------------------------------------------

    function requestRedeem(uint256 shares) external nonReentrant returns (uint256 requestId) {
        if (shares == 0) revert ZeroShares();
        if (block.timestamp < unlockAt[msg.sender]) revert SharesLocked(unlockAt[msg.sender]);
        if (balanceOf[msg.sender] < shares) revert InsufficientShares();

        if (msg.sender == manager) {
            uint256 unqueuedAfter = totalSupply - pendingRedeemShares - shares;
            if (unqueuedAfter > DEAD_SHARES) {
                _checkManagerExitInvariant(balanceOf[manager] - shares, totalSupply - shares);
            } else if (pendingRedeemShares > 0) {
                // Manager cannot queue ahead of or dilute below 5% while follower requests are still pending
                _checkManagerExitInvariant(balanceOf[manager] - shares, totalSupply - shares);
            }
        }

        balanceOf[msg.sender] -= shares;
        balanceOf[address(this)] += shares;
        pendingRedeemShares += shares;

        requestId = _redeemRequests.length;
        _redeemRequests.push(
            RedeemRequest({
                owner: msg.sender,
                shares: shares,
                createdAt: uint64(block.timestamp),
                status: RequestStatus.Pending
            })
        );

        emit RedeemRequested(requestId, msg.sender, shares);
    }

    function cancelRedeemRequest(uint256 requestId) external nonReentrant {
        if (requestId >= _redeemRequests.length) revert InvalidRedeemRequest();
        RedeemRequest storage req = _redeemRequests[requestId];
        if (req.owner != msg.sender || req.status != RequestStatus.Pending) revert InvalidRedeemRequest();

        uint256 shares = req.shares;
        req.status = RequestStatus.Cancelled;
        req.shares = 0;

        pendingRedeemShares -= shares;
        balanceOf[address(this)] -= shares;
        balanceOf[msg.sender] += shares;

        emit RedeemRequestCancelled(requestId, msg.sender, shares);
    }

    function processRedeemRequests(uint256 maxRequests) external nonReentrant returns (uint256 processed) {
        if (!isFlat()) revert VaultNotFlatUseQueue();
        if (maxRequests == 0) revert InvalidParams();

        _crystallizePerformanceFee();

        uint256 idx = nextRedeemRequestIndex;
        uint256 len = _redeemRequests.length;

        while (idx < len && processed < maxRequests) {
            RedeemRequest storage req = _redeemRequests[idx];
            if (req.status != RequestStatus.Pending) {
                unchecked {
                    ++idx;
                }
                continue;
            }

            uint256 shares = req.shares;
            uint256 usdcOut = Math.mulDiv(shares, totalAssets(), totalSupply);
            uint256 idle = IERC20(usdc).balanceOf(address(this));
            if (idle < usdcOut) {
                if (processed == 0) {
                    nextRedeemRequestIndex = idx;
                    revert InsufficientIdleLiquidity(usdcOut, idle);
                }
                break;
            }

            address owner = req.owner;
            req.status = RequestStatus.Processed;
            req.shares = 0;

            pendingRedeemShares -= shares;
            balanceOf[address(this)] -= shares;
            totalSupply -= shares;

            if (usdcOut > 0) {
                IERC20(usdc).safeTransfer(owner, usdcOut);
            }

            emit RedeemRequestProcessed(idx, owner, shares, usdcOut);

            unchecked {
                ++idx;
                ++processed;
            }
        }

        nextRedeemRequestIndex = idx;
    }

    function redeemRequestsCount() external view returns (uint256) {
        return _redeemRequests.length;
    }

    function getRedeemRequest(uint256 requestId)
        external
        view
        returns (address owner, uint256 shares, uint64 createdAt, uint8 status)
    {
        if (requestId >= _redeemRequests.length) revert InvalidRedeemRequest();
        RedeemRequest storage r = _redeemRequests[requestId];
        return (r.owner, r.shares, r.createdAt, uint8(r.status));
    }

    // -------------------------------------------------------------------------
    // Manager Trading & SequencerVault Controls
    // -------------------------------------------------------------------------

    function authorizeSession(address sessionKey, uint64 expiresAt) external onlyManager {
        if (sessionRegistry == address(0)) revert DependencyNotConfigured();
        ITradingSessionRegistry(sessionRegistry).authorize(sessionKey, expiresAt);
        emit SessionAuthorizedByVault(sessionKey, expiresAt);
    }

    function revokeSession(address sessionKey) external onlyManager {
        if (sessionRegistry == address(0)) revert DependencyNotConfigured();
        ITradingSessionRegistry(sessionRegistry).revoke(sessionKey);
    }

    function revokeAllSessions() external onlyManager {
        if (sessionRegistry == address(0)) revert DependencyNotConfigured();
        ITradingSessionRegistry(sessionRegistry).revokeAll();
        emit AllSessionsRevokedByVault();
    }

    function fundSequencerVault(uint256 usdcAmount) external onlyManager nonReentrant {
        if (sequencerVault == address(0)) revert DependencyNotConfigured();
        if (usdcAmount == 0) revert ZeroAmount();
        IERC20(usdc).forceApprove(sequencerVault, usdcAmount);
        ISequencerVault(sequencerVault).depositFor(usdc, usdcAmount, address(this));
        IERC20(usdc).forceApprove(sequencerVault, 0);
        emit SequencerVaultFunded(usdcAmount);
    }

    function requestSequencerWithdrawal(uint256 usdcAmount) external onlyManager {
        if (sequencerVault == address(0)) revert DependencyNotConfigured();
        if (usdcAmount == 0) revert ZeroAmount();
        ISequencerVault(sequencerVault).requestWithdrawal(usdc, usdcAmount);
        emit SequencerWithdrawalRequested(usdcAmount);
    }

    function executeSequencerWithdrawal() external nonReentrant returns (uint256 amount) {
        if (sequencerVault == address(0)) revert DependencyNotConfigured();
        amount = ISequencerVault(sequencerVault).executeWithdrawal(usdc, address(this));
        emit SequencerWithdrawalExecuted(amount);
    }

    function withdrawSequencerWithSignature(
        uint256 amount,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) external nonReentrant {
        if (sequencerVault == address(0)) revert DependencyNotConfigured();
        ISequencerVault(sequencerVault).withdrawWithSignature(usdc, amount, address(this), nonce, deadline, signature);
        emit SequencerWithdrawalExecuted(amount);
    }

    function setPaused(bool _paused) external onlyManager {
        paused = _paused;
        emit PausedSet(_paused);
    }

    // -------------------------------------------------------------------------
    // Multicall View Summary
    // -------------------------------------------------------------------------

    function getVaultSummary()
        external
        view
        returns (
            address manager_,
            string memory name_,
            string memory symbol_,
            string memory agentSlug_,
            uint16 performanceFeeBps_,
            uint32 lockupSeconds_,
            uint256 totalAssets_,
            uint256 idleUsdc_,
            uint256 sequencerUsdc_,
            uint256 totalSupply_,
            uint256 pricePerShareE18_,
            uint256 highWaterMarkPps_,
            uint256 managerShares_,
            uint256 pendingRedeemShares_,
            bool isFlat_,
            bool paused_
        )
    {
        idleUsdc_ = idleAssets();
        sequencerUsdc_ = sequencerAssets();
        totalAssets_ = idleUsdc_ + sequencerUsdc_;
        totalSupply_ = totalSupply;
        pricePerShareE18_ = totalSupply_ == 0 ? 1e18 : Math.mulDiv(totalAssets_, 1e18, totalSupply_);

        manager_ = manager;
        name_ = name;
        symbol_ = symbol;
        agentSlug_ = agentSlug;
        performanceFeeBps_ = performanceFeeBps;
        lockupSeconds_ = lockupSeconds;
        highWaterMarkPps_ = highWaterMarkPps;
        managerShares_ = balanceOf[manager_];
        pendingRedeemShares_ = pendingRedeemShares;
        isFlat_ = isFlat();
        paused_ = paused;
    }
}
