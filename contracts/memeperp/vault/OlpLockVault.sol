// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {IDepositUtils} from "../../deposit/IDepositUtils.sol";
import {IWithdrawalUtils} from "../../withdrawal/IWithdrawalUtils.sol";
import {IDepositCallbackReceiver} from "../../callback/IDepositCallbackReceiver.sol";
import {IWithdrawalCallbackReceiver} from "../../callback/IWithdrawalCallbackReceiver.sol";
import {IGasFeeCallbackReceiver} from "../../callback/IGasFeeCallbackReceiver.sol";
import {EventUtils} from "../../event/EventUtils.sol";

interface IOlpVaultHandlerStore {
    function dataStore() external view returns (address);
}

interface IOlpVaultDataStore {
    function containsBytes32(bytes32 setKey, bytes32 value) external view returns (bool);
}

interface IPerpExchangeRouter {
    function sendWnt(address receiver, uint256 amount) external payable;
    function sendTokens(address token, address receiver, uint256 amount) external payable;
    function createDeposit(IDepositUtils.CreateDepositParams calldata params) external payable returns (bytes32);
    function cancelDeposit(bytes32 key) external payable;
    function createWithdrawal(IWithdrawalUtils.CreateWithdrawalParams calldata params)
        external
        payable
        returns (bytes32);
    function cancelWithdrawal(bytes32 key) external payable;
}

/// @notice Custody for a market's creator LP. OLP is held here, so the creator cannot
/// call ExchangeRouter.createWithdrawal directly; withdrawals need a 7-day notice.
/// One clone per market, deployed by the factory.
contract OlpLockVault is ReentrancyGuard, IDepositCallbackReceiver, IWithdrawalCallbackReceiver, IGasFeeCallbackReceiver {
    using SafeERC20 for IERC20;

    uint256 public constant LOCK_SECONDS = 7 days;
    uint256 public constant EMERGENCY_DELAY = 3 days;
    uint256 private constant CALLBACK_GAS_LIMIT = 200_000;
    // Only one deposit can be in flight, so a dust deposit could hold the queue; deposits start at 10 USDC.
    uint256 public constant MIN_DEPOSIT_USDC = 10e6;
    // A perpetual exchange core request is executed or cancelled (expired) well within this; after it anyone can settle a stuck deposit.
    uint256 public constant STALE_DEPOSIT_SECONDS = 1 days;

    address public factory;
    address public market;
    address public marketToken;
    address public usdc;
    address public exchangeRouter;
    address public router;
    address public depositVault;
    address public withdrawalVault;
    address public depositHandler;
    address public withdrawalHandler;
    address public emergencyAdmin;
    bool public initialized;
    uint256 public minDepositAmount;

    /// OLP credited to creators and still held by this vault.
    uint256 public totalShares;
    mapping(address => uint256) public shares;
    address public creator;
    mapping(address => bool) public authorizedDepositors;

    struct WithdrawalRequest {
        uint256 amount;
        uint64 unlockAt;
        bool active;
    }

    mapping(address => WithdrawalRequest) public requests;

    struct Emergency {
        uint256 amount;
        uint64 executeAt;
        bool active;
    }

    mapping(address => Emergency) public emergencies;

    struct PendingDeposit {
        address account;
        uint64 createdAt;
        uint256 usdcAmount;
    }

    bytes32 public pendingDepositKey;
    mapping(bytes32 => PendingDeposit) public pendingDeposits;
    mapping(bytes32 => address) public pendingWithdrawals;
    mapping(bytes32 => uint256) public pendingWithdrawalAmounts;
    mapping(bytes32 => uint64) public pendingWithdrawalCreatedAt;
    // A withdrawal notice cannot end before this (creator seed LP minimum lock, default 7 days).
    mapping(address => uint64) public lockedUntil;
    mapping(bytes32 => address) private feeRefundAccount;

    event Initialized(address indexed market, address indexed marketToken);
    event Locked(address indexed account, uint256 amount, bool initial);
    event WithdrawalRequested(address indexed account, uint256 amount, uint64 unlockAt);
    event WithdrawalRequestCancelled(address indexed account, uint256 amount);
    event WithdrawalSubmitted(address indexed account, bytes32 indexed key, uint256 amount);
    event Withdrawn(address indexed account, bytes32 indexed key, uint256 amount);
    event WithdrawalCancelled(address indexed account, bytes32 indexed key, uint256 amount);
    event EmergencyQueued(address indexed account, uint256 amount, uint64 executeAt);
    event EmergencyCancelled(address indexed account, uint256 amount);
    event EmergencyExecuted(address indexed account, uint256 amount);
    event DepositorUpdated(address indexed account, bool allowed);

    error NotFactory();
    error NotHandler();
    error NotEmergencyAdmin();
    error NotAuthorizedDepositor();
    error NoEmergency();
    error AlreadyInitialized();
    error NotInitialized();
    error InvalidAmount();
    error InsufficientShares();
    error RequestActive();
    error NoRequest();
    error TooEarly();
    error DepositPending();
    error InvalidFee();

    modifier onlyFactory() {
        if (msg.sender != factory) revert NotFactory();
        _;
    }

    modifier onlyInitialized() {
        if (!initialized) revert NotInitialized();
        _;
    }

    constructor() {
        initialized = true;
    }

    function initialize(
        address factory_,
        address market_,
        address marketToken_,
        address usdc_,
        address exchangeRouter_,
        address router_,
        address depositVault_,
        address withdrawalVault_,
        address depositHandler_,
        address withdrawalHandler_,
        address emergencyAdmin_
    ) external {
        if (initialized) revert AlreadyInitialized();
        if (
            factory_ == address(0) || market_ == address(0) || marketToken_ == address(0)
                || usdc_ == address(0) || exchangeRouter_ == address(0) || router_ == address(0)
                || depositVault_ == address(0) || withdrawalVault_ == address(0)
                || depositHandler_ == address(0) || withdrawalHandler_ == address(0)
                || emergencyAdmin_ == address(0)
        ) revert NotInitialized();
        initialized = true;
        factory = factory_;
        market = market_;
        marketToken = marketToken_;
        usdc = usdc_;
        uint8 dec = 18;
        try IERC20Metadata(usdc_).decimals() returns (uint8 d) {
            dec = d;
        } catch {}
        if (dec > 18) revert InvalidAmount();
        minDepositAmount = 10 * (10 ** dec);
        exchangeRouter = exchangeRouter_;
        router = router_;
        depositVault = depositVault_;
        withdrawalVault = withdrawalVault_;
        depositHandler = depositHandler_;
        withdrawalHandler = withdrawalHandler_;
        emergencyAdmin = emergencyAdmin_;
        IERC20(marketToken_).forceApprove(router_, type(uint256).max);
        IERC20(usdc_).forceApprove(router_, type(uint256).max);
        emit Initialized(market_, marketToken_);
    }

    /// @notice Allows the factory to override the minimum deposit threshold for non-stablecoin assets (e.g., high- or low-unit-price coin-margined tokens), preventing a fixed 10-token floor from blocking LP additions or weakening dust protection.
    function setMinDepositAmount(uint256 minAmount) external onlyFactory onlyInitialized {
        if (minAmount == 0) revert InvalidAmount();
        minDepositAmount = minAmount;
    }

    /// @notice Credit OLP the factory seeded for the creator during market creation.
    function creditInitial(address account, uint256 amount) external onlyFactory onlyInitialized {
        if (amount == 0) revert InvalidAmount();
        _authorizeInitial(account);
        shares[account] += amount;
        totalShares += amount;
        emit Locked(account, amount, true);
    }

    /// @notice Same, with a minimum lock: a withdrawal requested earlier still unlocks no sooner than `until`.
    function creditInitialLocked(address account, uint256 amount, uint64 until) external onlyFactory onlyInitialized {
        if (amount == 0) revert InvalidAmount();
        _authorizeInitial(account);
        shares[account] += amount;
        totalShares += amount;
        if (until > lockedUntil[account]) lockedUntil[account] = until;
        emit Locked(account, amount, true);
    }

    function _authorizeInitial(address account) private {
        if (creator == address(0)) creator = account;
        if (!authorizedDepositors[account]) {
            authorizedDepositors[account] = true;
            emit DepositorUpdated(account, true);
        }
    }

    /// @notice Grants or revokes permission to submit async `depositUsdc` requests using this vault's single pending slot.
    function setDepositor(address account, bool allowed) external onlyInitialized {
        if (msg.sender != creator && msg.sender != factory && msg.sender != emergencyAdmin && !_isDynamicController(msg.sender)) {
            revert NotAuthorizedDepositor();
        }
        if (account == address(0)) revert InvalidAmount();
        authorizedDepositors[account] = allowed;
        emit DepositorUpdated(account, allowed);
    }

    function _isAuthorizedDepositor(address account) internal view returns (bool) {
        if (authorizedDepositors[account]) {
            return true;
        }
        return _isDynamicController(account);
    }

    function _staticCallAddress(address target, bytes memory payload) private view returns (address result) {
        if (target == address(0) || target.code.length == 0) return address(0);
        (bool ok, bytes memory data) = target.staticcall(payload);
        if (ok && data.length >= 32) {
            result = abi.decode(data, (address));
        }
    }

    function _isDynamicController(address account) internal view returns (bool) {
        if (market == address(0)) return false;
        address mktReg = _staticCallAddress(factory, abi.encodeWithSignature("registry()"));
        if (mktReg == address(0) || mktReg.code.length == 0) return false;

        (bool okMod, bytes memory modData) = mktReg.staticcall(abi.encodeWithSignature("modules(address)", market));
        if (!okMod || modData.length < 256) return false;
        address token;
        address mktDev;
        assembly {
            token := mload(add(modData, 64))
            mktDev := mload(add(modData, 224))
        }
        if (mktDev != address(0) && mktDev == account) return true;
        if (token == address(0)) return false;

        (bool okIso, bytes memory isoData) = mktReg.staticcall(abi.encodeWithSignature("isIsolatedMarket(address)", market));
        if (okIso && isoData.length >= 32 && abi.decode(isoData, (bool))) return false;

        address lf = _staticCallAddress(factory, abi.encodeWithSignature("launchFactory()"));
        address pr = _staticCallAddress(lf, abi.encodeWithSignature("registry()"));
        address ctrl = _staticCallAddress(pr, abi.encodeWithSignature("controllerOf(address)", token));
        return ctrl != address(0) && ctrl == account;
    }

    /// @notice Lock OLP the caller already holds (second step of an LP add).
    function depositOlp(uint256 amount) external nonReentrant onlyInitialized {
        if (amount == 0) revert InvalidAmount();
        IERC20(marketToken).safeTransferFrom(msg.sender, address(this), amount);
        shares[msg.sender] += amount;
        totalShares += amount;
        emit Locked(msg.sender, amount, false);
    }

    /// @notice One-step LP add: USDC is deposited to the perpetual exchange core with this vault as receiver.
    /// Restricted to the market creator or authorized depositors so external dust cannot grief `pendingDepositKey`.
    function depositUsdc(uint256 amount, uint256 minOlp, uint256 execFee)
        external
        payable
        nonReentrant
        onlyInitialized
        returns (bytes32 key)
    {
        if (!_isAuthorizedDepositor(msg.sender)) revert NotAuthorizedDepositor();
        if (amount < minDepositAmount || execFee == 0 || msg.value != execFee) revert InvalidFee();
        if (pendingDepositKey != bytes32(0)) revert DepositPending();
        uint256 usdcBefore = IERC20(usdc).balanceOf(address(this));
        IERC20(usdc).safeTransferFrom(msg.sender, address(this), amount);
        uint256 actualAmount = IERC20(usdc).balanceOf(address(this)) - usdcBefore;
        if (actualAmount < minDepositAmount) revert InvalidFee();
        IPerpExchangeRouter(exchangeRouter).sendWnt{value: execFee}(depositVault, execFee);
        IPerpExchangeRouter(exchangeRouter).sendTokens(usdc, depositVault, actualAmount);
        key = IPerpExchangeRouter(exchangeRouter).createDeposit(
            IDepositUtils.CreateDepositParams({
                addresses: IDepositUtils.CreateDepositParamsAddresses({
                    receiver: address(this),
                    callbackContract: address(this),
                    uiFeeReceiver: address(0),
                    market: market,
                    initialLongToken: usdc,
                    initialShortToken: usdc,
                    longTokenSwapPath: new address[](0),
                    shortTokenSwapPath: new address[](0)
                }),
                minMarketTokens: minOlp,
                shouldUnwrapNativeToken: false,
                executionFee: execFee,
                callbackGasLimit: CALLBACK_GAS_LIMIT,
                dataList: new bytes32[](0)
            })
        );
        pendingDepositKey = key;
        pendingDeposits[key] =
            PendingDeposit({account: msg.sender, createdAt: uint64(block.timestamp), usdcAmount: actualAmount});
        feeRefundAccount[key] = msg.sender;
    }

    /// @notice Settle a deposit whose callback never arrived (e.g. it ran out of gas), so the one-deposit
    /// queue cannot stay blocked. After STALE_DEPOSIT_SECONDS the request has been executed or cancelled by the perpetual exchange core: if it
    /// minted, the excess tokens are the depositor's shares; if it was cancelled, the refunded USDC sits here and goes
    /// back to the depositor. Anyone may call it.
    function settleStaleDeposit() external nonReentrant onlyInitialized {
        bytes32 key = pendingDepositKey;
        PendingDeposit memory p = pendingDeposits[key];
        if (key == bytes32(0) || p.account == address(0)) revert NoRequest();
        if (block.timestamp < uint256(p.createdAt) + STALE_DEPOSIT_SECONDS) revert TooEarly();
        // The perpetual exchange core does not cancel an expired request by itself: settle only once the request is gone from the core, or a later
        // cancellation would refund USDC with no depositor on record (and a dust transfer could fake "minted").
        address store = IOlpVaultHandlerStore(depositHandler).dataStore();
        if (IOlpVaultDataStore(store).containsBytes32(keccak256(abi.encode("DEPOSIT_LIST")), key)) revert DepositPending();
        uint256 minted = IERC20(marketToken).balanceOf(address(this)) - totalShares;
        // The refund is checked first. This vault holds no USDC of its own, so the deposit's USDC being
        // here means the perpetual exchange core cancelled it; a token sent in to fake "minted" must not swallow that refund. Excess tokens
        // go to the depositor either way.
        bool refunded = IERC20(usdc).balanceOf(address(this)) >= p.usdcAmount;
        if (minted == 0 && !refunded) revert DepositPending();
        pendingDepositKey = bytes32(0);
        delete pendingDeposits[key];
        delete feeRefundAccount[key];
        if (refunded) {
            IERC20(usdc).safeTransfer(p.account, p.usdcAmount);
        } else if (minted != 0) {
            shares[p.account] += minted;
            totalShares += minted;
            emit Locked(p.account, minted, false);
        }
    }

    /// @notice Permissionlessly cancels a stuck perpetual exchange core deposit still in `DEPOSIT_LIST` after `STALE_DEPOSIT_SECONDS`
    /// (e.g. if `minOlp` was set too high and no keeper cancelled it), unlocking the single-slot deposit queue.
    function cancelStaleDeposit() external nonReentrant onlyInitialized {
        bytes32 key = pendingDepositKey;
        PendingDeposit memory p = pendingDeposits[key];
        if (key == bytes32(0) || p.account == address(0)) revert NoRequest();
        if (block.timestamp < uint256(p.createdAt) + STALE_DEPOSIT_SECONDS) revert TooEarly();
        uint256 bnbBefore = address(this).balance;
        IPerpExchangeRouter(exchangeRouter).cancelDeposit(key);
        delete feeRefundAccount[key];
        // If afterDepositCancellation ran out of gas inside CallbackUtils, settle the refund directly here.
        if (pendingDepositKey == key && IERC20(usdc).balanceOf(address(this)) >= p.usdcAmount) {
            pendingDepositKey = bytes32(0);
            delete pendingDeposits[key];
            IERC20(usdc).safeTransfer(p.account, p.usdcAmount);
        }
        uint256 feeRefund = address(this).balance > bnbBefore ? address(this).balance - bnbBefore : 0;
        if (feeRefund > 0) {
            // Best-effort native fee return so a reverting `receive()` on `p.account` cannot block queue recovery.
            (bool ok,) = p.account.call{value: feeRefund}("");
            ok;
        }
    }

    function requestWithdrawal(uint256 amount) external onlyInitialized {
        WithdrawalRequest storage r = requests[msg.sender];
        if (r.active) revert RequestActive();
        if (amount == 0 || shares[msg.sender] < amount) revert InsufficientShares();
        shares[msg.sender] -= amount;
        uint64 unlockAt = uint64(block.timestamp + LOCK_SECONDS);
        if (lockedUntil[msg.sender] > unlockAt) unlockAt = lockedUntil[msg.sender];
        requests[msg.sender] = WithdrawalRequest({amount: amount, unlockAt: unlockAt, active: true});
        emit WithdrawalRequested(msg.sender, amount, unlockAt);
    }

    function cancelWithdrawal() external onlyInitialized {
        WithdrawalRequest storage r = requests[msg.sender];
        if (!r.active) revert NoRequest();
        uint256 amount = r.amount;
        shares[msg.sender] += amount;
        delete requests[msg.sender];
        emit WithdrawalRequestCancelled(msg.sender, amount);
    }

    /// @notice After the 7-day notice: hand OLP to the perpetual exchange core. USDC goes straight to the creator.
    function executeWithdrawal(uint256 minUsdc, uint256 execFee)
        external
        payable
        nonReentrant
        onlyInitialized
        returns (bytes32 key)
    {
        WithdrawalRequest storage r = requests[msg.sender];
        if (!r.active) revert NoRequest();
        if (block.timestamp < r.unlockAt) revert TooEarly();
        if (execFee == 0 || msg.value != execFee) revert InvalidFee();
        uint256 amount = r.amount;
        delete requests[msg.sender];
        if (totalShares < amount) revert InsufficientShares();
        totalShares -= amount;

        IPerpExchangeRouter(exchangeRouter).sendWnt{value: execFee}(withdrawalVault, execFee);
        IPerpExchangeRouter(exchangeRouter).sendTokens(marketToken, withdrawalVault, amount);
        uint256 half = minUsdc / 2;
        key = IPerpExchangeRouter(exchangeRouter).createWithdrawal(
            IWithdrawalUtils.CreateWithdrawalParams({
                addresses: IWithdrawalUtils.CreateWithdrawalParamsAddresses({
                    receiver: msg.sender,
                    callbackContract: address(this),
                    uiFeeReceiver: address(0),
                    market: market,
                    longTokenSwapPath: new address[](0),
                    shortTokenSwapPath: new address[](0)
                }),
                minLongTokenAmount: half,
                minShortTokenAmount: minUsdc - half,
                shouldUnwrapNativeToken: false,
                executionFee: execFee,
                callbackGasLimit: CALLBACK_GAS_LIMIT,
                dataList: new bytes32[](0)
            })
        );
        pendingWithdrawals[key] = msg.sender;
        pendingWithdrawalAmounts[key] = amount;
        pendingWithdrawalCreatedAt[key] = uint64(block.timestamp);
        feeRefundAccount[key] = msg.sender;
        emit WithdrawalSubmitted(msg.sender, key, amount);
    }

    /// @notice Cancels a pending withdrawal (by its owner anytime after exchange core expiry, or permissionlessly after
    /// `STALE_DEPOSIT_SECONDS`) and restores locked shares if the callback did not already run.
    function cancelStaleWithdrawal(bytes32 key) external nonReentrant onlyInitialized {
        address account = pendingWithdrawals[key];
        uint256 amount = pendingWithdrawalAmounts[key];
        if (account == address(0) || amount == 0) revert NoRequest();
        if (msg.sender != account) {
            uint64 createdAt = pendingWithdrawalCreatedAt[key];
            if (createdAt == 0 || block.timestamp < uint256(createdAt) + STALE_DEPOSIT_SECONDS) revert TooEarly();
        }
        uint256 bnbBefore = address(this).balance;
        address store = IOlpVaultHandlerStore(withdrawalHandler).dataStore();
        bool listed = IOlpVaultDataStore(store).containsBytes32(keccak256(abi.encode("WITHDRAWAL_LIST")), key);
        uint256 olpBefore = IERC20(marketToken).balanceOf(address(this));
        if (listed) {
            IPerpExchangeRouter(exchangeRouter).cancelWithdrawal(key);
        } else {
            if (msg.sender != emergencyAdmin) revert NoRequest();
            if (olpBefore < totalShares + amount) revert NoRequest();
        }
        uint256 olpAfter = IERC20(marketToken).balanceOf(address(this));
        delete feeRefundAccount[key];
        if (
            pendingWithdrawals[key] == account &&
            olpAfter >= totalShares + amount &&
            (!listed || olpAfter >= olpBefore + amount)
        ) {
            delete pendingWithdrawals[key];
            delete pendingWithdrawalAmounts[key];
            delete pendingWithdrawalCreatedAt[key];
            shares[account] += amount;
            totalShares += amount;
            emit WithdrawalCancelled(account, key, amount);
        }
        uint256 feeRefund = address(this).balance > bnbBefore ? address(this).balance - bnbBefore : 0;
        if (feeRefund > 0) {
            (bool ok,) = account.call{value: feeRefund}("");
            ok;
        }
    }

    /// @notice Emergency exit: the admin can only return an account's OLP to that account,
    /// and only after a public EMERGENCY_DELAY. It cannot redirect funds anywhere else.
    function queueEmergency(address account, uint256 amount) external onlyInitialized {
        if (msg.sender != emergencyAdmin) revert NotEmergencyAdmin();
        if (emergencies[account].active) revert RequestActive();
        uint256 locked = shares[account] + requests[account].amount;
        if (amount == 0 || amount > locked) revert InsufficientShares();
        uint64 executeAt = uint64(block.timestamp + EMERGENCY_DELAY);
        emergencies[account] = Emergency({amount: amount, executeAt: executeAt, active: true});
        emit EmergencyQueued(account, amount, executeAt);
    }

    function cancelEmergency(address account) external onlyInitialized {
        if (msg.sender != emergencyAdmin) revert NotEmergencyAdmin();
        Emergency memory e = emergencies[account];
        if (!e.active) revert NoEmergency();
        delete emergencies[account];
        emit EmergencyCancelled(account, e.amount);
    }

    /// @notice Permissionless once the delay passed; the OLP always goes to the account.
    function executeEmergency(address account) external nonReentrant onlyInitialized {
        Emergency memory e = emergencies[account];
        if (!e.active) revert NoEmergency();
        if (block.timestamp < e.executeAt) revert TooEarly();
        delete emergencies[account];
        uint256 fromShares = e.amount < shares[account] ? e.amount : shares[account];
        shares[account] -= fromShares;
        uint256 rest = e.amount - fromShares;
        if (rest > 0) {
            WithdrawalRequest storage r = requests[account];
            r.amount -= rest;
            if (r.amount == 0) delete requests[account];
        }
        if (totalShares < e.amount) revert InsufficientShares();
        totalShares -= e.amount;
        IERC20(marketToken).safeTransfer(account, e.amount);
        emit EmergencyExecuted(account, e.amount);
    }

    /// @notice Locked OLP for an account, including an active withdrawal notice.
    function lockedBalance(address account) external view returns (uint256) {
        return shares[account] + requests[account].amount;
    }

    function afterDepositExecution(
        bytes32 key,
        EventUtils.EventLogData memory,
        EventUtils.EventLogData memory eventData
    )
        external
        onlyInitialized
    {
        if (msg.sender != depositHandler) revert NotHandler();
        PendingDeposit memory p = pendingDeposits[key];
        if (p.account == address(0)) return;
        if (pendingDepositKey == key) pendingDepositKey = bytes32(0);
        delete pendingDeposits[key];
        uint256 bal = IERC20(marketToken).balanceOf(address(this));
        uint256 avail = bal > totalShares ? bal - totalShares : 0;
        uint256 minted = eventData.uintItems.items.length > 0 ? eventData.uintItems.items[0].value : avail;
        if (minted > avail) minted = avail;
        if (minted == 0) return;
        shares[p.account] += minted;
        totalShares += minted;
        emit Locked(p.account, minted, false);
    }

    function afterDepositCancellation(bytes32 key, EventUtils.EventLogData memory, EventUtils.EventLogData memory)
        external
        onlyInitialized
    {
        if (msg.sender != depositHandler) revert NotHandler();
        PendingDeposit memory p = pendingDeposits[key];
        if (p.account == address(0)) return;
        if (pendingDepositKey == key) pendingDepositKey = bytes32(0);
        delete pendingDeposits[key];
        IERC20(usdc).safeTransfer(p.account, p.usdcAmount);
    }

    function afterWithdrawalExecution(bytes32 key, EventUtils.EventLogData memory, EventUtils.EventLogData memory)
        external
        onlyInitialized
    {
        if (msg.sender != withdrawalHandler) revert NotHandler();
        address account = pendingWithdrawals[key];
        if (account == address(0)) return;
        uint256 amount = pendingWithdrawalAmounts[key];
        delete pendingWithdrawals[key];
        delete pendingWithdrawalAmounts[key];
        delete pendingWithdrawalCreatedAt[key];
        emit Withdrawn(account, key, amount);
    }

    function afterWithdrawalCancellation(bytes32 key, EventUtils.EventLogData memory, EventUtils.EventLogData memory)
        external
        onlyInitialized
    {
        if (msg.sender != withdrawalHandler) revert NotHandler();
        address account = pendingWithdrawals[key];
        if (account == address(0)) return;
        uint256 amount = pendingWithdrawalAmounts[key];
        delete pendingWithdrawals[key];
        delete pendingWithdrawalAmounts[key];
        delete pendingWithdrawalCreatedAt[key];
        shares[account] += amount;
        totalShares += amount;
        emit WithdrawalCancelled(account, key, amount);
    }

    function refundExecutionFee(bytes32 key, EventUtils.EventLogData memory) external payable onlyInitialized {
        if (msg.sender != depositHandler && msg.sender != withdrawalHandler) revert NotHandler();
        address target = feeRefundAccount[key];
        delete feeRefundAccount[key];
        if (msg.value > 0 && target != address(0)) {
            (bool ok,) = target.call{value: msg.value}("");
            ok;
        }
    }

    receive() external payable {}
}
