// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {IOlvDepositUtils} from "../../olv/olvDeposit/IOlvDepositUtils.sol";
import {IOlvWithdrawalUtils} from "../../olv/olvWithdrawal/IOlvWithdrawalUtils.sol";
import {IOlvDepositCallbackReceiver} from "../../callback/IOlvDepositCallbackReceiver.sol";
import {IOlvWithdrawalCallbackReceiver} from "../../callback/IOlvWithdrawalCallbackReceiver.sol";
import {IGasFeeCallbackReceiver} from "../../callback/IGasFeeCallbackReceiver.sol";
import {EventUtils} from "../../event/EventUtils.sol";

interface IOlvVaultHandlerStore {
    function dataStore() external view returns (address);
}

interface IOlvVaultDataStore {
    function containsBytes32(bytes32 setKey, bytes32 value) external view returns (bool);
    function getAddressValuesAt(bytes32 setKey, uint256 start, uint256 end) external view returns (address[] memory);
}

interface IOlvRouter {
    function sendWnt(address receiver, uint256 amount) external payable;
    function sendTokens(address token, address receiver, uint256 amount) external payable;
    function createOlvDeposit(IOlvDepositUtils.CreateOlvDepositParams calldata params)
        external
        payable
        returns (bytes32);
    function cancelOlvDeposit(bytes32 key) external;
    function createOlvWithdrawal(IOlvWithdrawalUtils.CreateOlvWithdrawalParams calldata params)
        external
        payable
        returns (bytes32);
    function cancelOlvWithdrawal(bytes32 key) external;
}

/// @notice Custody for a project's creator LP when its markets share one OLV (e.g. BTC / ETH / XAU shared liquidity).
/// Same rules as OlpLockVault, one level up: the vault holds OLV tokens instead of one market's OLP, so the
/// creator's seed backs every market of the project and the OLV keeper moves it to where it is used. Withdrawals need
/// a 7-day notice; the emergency admin can only return an account's OLV to that account after a public delay.
/// One clone per project, deployed by the factory with the project's OLV; each new market's seed is credited here.
contract OlvLockVault is
    ReentrancyGuard,
    IOlvDepositCallbackReceiver,
    IOlvWithdrawalCallbackReceiver,
    IGasFeeCallbackReceiver
{
    using SafeERC20 for IERC20;

    uint256 public constant LOCK_SECONDS = 7 days;
    uint256 public constant EMERGENCY_DELAY = 3 days;
    uint256 private constant CALLBACK_GAS_LIMIT = 200_000;
    // Only one deposit can be in flight, so a dust deposit could hold the queue; deposits start at 10 USDC.
    uint256 public constant MIN_DEPOSIT_USDC = 10e6;
    // Minimum deposit dynamically scaled by usdc_.decimals() (10 * 10**dec) to support both 6- and 18-decimal USDC.
    uint256 public minDepositAmount;
    // A perpetual exchange core request is executed or cancelled (expired) well within this; after it anyone can settle a stuck deposit.
    uint256 public constant STALE_DEPOSIT_SECONDS = 1 days;

    address public factory;
    address public olv;
    address public usdc;
    address public olvRouter;
    address public router;
    address public olvVault;
    address public olvDepositHandler;
    address public olvWithdrawalHandler;
    address public emergencyAdmin;
    bool public initialized;

    /// OLV credited to creators and still held by this vault.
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
    mapping(bytes32 => address) private feeRefundAccount;

    event Initialized(address indexed olv);
    event Locked(address indexed account, uint256 amount, bool initial);
    event WithdrawalRequested(address indexed account, uint256 amount, uint64 unlockAt);
    event WithdrawalRequestCancelled(address indexed account, uint256 amount);
    event WithdrawalSubmitted(address indexed account, bytes32 indexed key, address indexed market, uint256 amount);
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
        address olv_,
        address usdc_,
        address olvRouter_,
        address router_,
        address olvVault_,
        address olvDepositHandler_,
        address olvWithdrawalHandler_,
        address emergencyAdmin_
    ) external {
        if (initialized) revert AlreadyInitialized();
        if (
            factory_ == address(0) || olv_ == address(0) || usdc_ == address(0) || olvRouter_ == address(0)
                || router_ == address(0) || olvVault_ == address(0) || olvDepositHandler_ == address(0)
                || olvWithdrawalHandler_ == address(0) || emergencyAdmin_ == address(0)
        ) revert NotInitialized();
        initialized = true;
        factory = factory_;
        olv = olv_;
        usdc = usdc_;
        uint8 dec = IERC20Metadata(usdc_).decimals();
        if (dec > 18) revert InvalidAmount();
        minDepositAmount = 10 * (10 ** dec);
        olvRouter = olvRouter_;
        router = router_;
        olvVault = olvVault_;
        olvDepositHandler = olvDepositHandler_;
        olvWithdrawalHandler = olvWithdrawalHandler_;
        emergencyAdmin = emergencyAdmin_;
        // OlvRouter.sendTokens pulls through Router.pluginTransfer
        IERC20(olv_).forceApprove(router_, type(uint256).max);
        IERC20(usdc_).forceApprove(router_, type(uint256).max);
        emit Initialized(olv_);
    }

    /// @notice Credit OLV the factory minted for the creator while seeding a new market of the project.
    function creditInitial(address account, uint256 amount) external onlyFactory onlyInitialized {
        if (amount == 0) revert InvalidAmount();
        if (creator == address(0)) creator = account;
        if (!authorizedDepositors[account]) {
            authorizedDepositors[account] = true;
            emit DepositorUpdated(account, true);
        }
        shares[account] += amount;
        totalShares += amount;
        emit Locked(account, amount, true);
    }

    /// @notice Grants or revokes permission to submit async `depositUsdc` requests using this vault's single pending slot.
    function setDepositor(address account, bool allowed) external onlyInitialized {
        if (msg.sender != creator && msg.sender != factory && msg.sender != emergencyAdmin && !_isDynamicOlvController(msg.sender)) {
            revert NotAuthorizedDepositor();
        }
        if (account == address(0)) revert InvalidAmount();
        authorizedDepositors[account] = allowed;
        emit DepositorUpdated(account, allowed);
    }

    function _staticCallAddress(address target, bytes memory payload) private view returns (address result) {
        if (target == address(0) || target.code.length == 0) return address(0);
        (bool ok, bytes memory data) = target.staticcall(payload);
        if (ok && data.length >= 32) {
            result = abi.decode(data, (address));
        }
    }

    function _isDynamicOlvController(address account) internal view returns (bool) {
        address store = _staticCallAddress(factory, abi.encodeWithSignature("dataStore()"));
        if (store == address(0) || store.code.length == 0) return false;
        bytes32 setKey = keccak256(abi.encode(keccak256(abi.encode("OLV_SUPPORTED_MARKET_LIST")), olv));
        try IOlvVaultDataStore(store).getAddressValuesAt(setKey, 0, 1) returns (address[] memory mkts) {
            if (mkts.length == 0) return false;
            return _isDynamicControllerForMarket(account, mkts[0]);
        } catch {
            return false;
        }
    }

    function _isAuthorizedDepositor(address account, address market_) internal view returns (bool) {
        if (authorizedDepositors[account]) {
            return true;
        }
        return _isDynamicControllerForMarket(account, market_);
    }

    function _isDynamicControllerForMarket(address account, address market_) internal view returns (bool) {
        if (market_ == address(0)) {
            return false;
        }
        // Dynamic fallback: allow the current ProjectRegistry controller of this vault's project token (e.g. after a
        // 2-step controller transfer), verified via `factory.projectLpVault(token) == address(this)`.
        address mktReg = _staticCallAddress(factory, abi.encodeWithSignature("registry()"));
        if (mktReg == address(0) || mktReg.code.length == 0) return false;

        (bool okMod, bytes memory modData) = mktReg.staticcall(abi.encodeWithSignature("modules(address)", market_));
        if (!okMod || modData.length < 256) return false;
        address token;
        assembly {
            token := mload(add(modData, 64))
        }
        if (token == address(0)) return false;
        if (_staticCallAddress(factory, abi.encodeWithSignature("projectLpVault(address)", token)) != address(this)) {
            return false;
        }

        address lf = _staticCallAddress(factory, abi.encodeWithSignature("launchFactory()"));
        address pr = _staticCallAddress(lf, abi.encodeWithSignature("registry()"));
        address ctrl = _staticCallAddress(pr, abi.encodeWithSignature("controllerOf(address)", token));
        return ctrl != address(0) && ctrl == account;
    }

    /// @notice Lock OLV the caller already holds.
    function depositOlv(uint256 amount) external nonReentrant onlyInitialized {
        if (amount == 0) revert InvalidAmount();
        IERC20(olv).safeTransferFrom(msg.sender, address(this), amount);
        shares[msg.sender] += amount;
        totalShares += amount;
        emit Locked(msg.sender, amount, false);
    }

    /// @notice One-step LP add: USDC enters the OLV through `market` (any enabled market of the project; the frontend
    /// picks the one the OLV keeper is short of) with this vault as receiver. Restricted to the project creator or
    /// authorized depositors so external dust deposits cannot grief the single `pendingDepositKey` slot.
    function depositUsdc(address market, uint256 amount, uint256 minOlv, uint256 execFee)
        external
        payable
        nonReentrant
        onlyInitialized
        returns (bytes32 key)
    {
        if (!_isAuthorizedDepositor(msg.sender, market)) revert NotAuthorizedDepositor();
        if (amount < minDepositAmount || execFee == 0 || msg.value != execFee) revert InvalidFee();
        if (pendingDepositKey != bytes32(0)) revert DepositPending();
        IERC20(usdc).safeTransferFrom(msg.sender, address(this), amount);
        IOlvRouter(olvRouter).sendWnt{value: execFee}(olvVault, execFee);
        IOlvRouter(olvRouter).sendTokens(usdc, olvVault, amount);
        key = IOlvRouter(olvRouter).createOlvDeposit(
            IOlvDepositUtils.CreateOlvDepositParams({
                addresses: IOlvDepositUtils.CreateOlvDepositParamsAddresses({
                    olv: olv,
                    market: market,
                    receiver: address(this),
                    callbackContract: address(this),
                    uiFeeReceiver: address(0),
                    initialLongToken: usdc,
                    initialShortToken: usdc,
                    longTokenSwapPath: new address[](0),
                    shortTokenSwapPath: new address[](0)
                }),
                minOlvTokens: minOlv,
                executionFee: execFee,
                callbackGasLimit: CALLBACK_GAS_LIMIT,
                shouldUnwrapNativeToken: false,
                isMarketTokenDeposit: false,
                dataList: new bytes32[](0)
            })
        );
        pendingDepositKey = key;
        pendingDeposits[key] = PendingDeposit({account: msg.sender, createdAt: uint64(block.timestamp), usdcAmount: amount});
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
        address store = IOlvVaultHandlerStore(olvDepositHandler).dataStore();
        if (IOlvVaultDataStore(store).containsBytes32(keccak256(abi.encode("OLV_DEPOSIT_LIST")), key)) revert DepositPending();
        uint256 minted = IERC20(olv).balanceOf(address(this)) - totalShares;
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

    /// @notice Permissionlessly cancels a stuck OLV deposit still in `OLV_DEPOSIT_LIST` after `STALE_DEPOSIT_SECONDS`,
    /// unlocking the single-slot deposit queue and refunding USDC to the depositor.
    function cancelStaleDeposit() external nonReentrant onlyInitialized {
        bytes32 key = pendingDepositKey;
        PendingDeposit memory p = pendingDeposits[key];
        if (key == bytes32(0) || p.account == address(0)) revert NoRequest();
        if (block.timestamp < uint256(p.createdAt) + STALE_DEPOSIT_SECONDS) revert TooEarly();
        uint256 bnbBefore = address(this).balance;
        IOlvRouter(olvRouter).cancelOlvDeposit(key);
        delete feeRefundAccount[key];
        if (pendingDepositKey == key && IERC20(usdc).balanceOf(address(this)) >= p.usdcAmount) {
            pendingDepositKey = bytes32(0);
            delete pendingDeposits[key];
            IERC20(usdc).safeTransfer(p.account, p.usdcAmount);
        }
        uint256 feeRefund = address(this).balance > bnbBefore ? address(this).balance - bnbBefore : 0;
        if (feeRefund > 0) {
            (bool ok,) = p.account.call{value: feeRefund}("");
            ok;
        }
    }

    /// @notice Start the 7-day notice. The amount stops counting as the caller's free shares right away.
    function requestWithdrawal(uint256 amount) external onlyInitialized {
        WithdrawalRequest storage r = requests[msg.sender];
        if (r.active) revert RequestActive();
        if (amount == 0 || shares[msg.sender] < amount) revert InsufficientShares();
        shares[msg.sender] -= amount;
        uint64 unlockAt = uint64(block.timestamp + LOCK_SECONDS);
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

    /// @notice After the 7-day notice: hand OLV to the perpetual exchange core, which withdraws it through `market` (one with enough free
    /// liquidity; a closed market, e.g. gold at the weekend, cannot be used). USDC goes straight to the creator.
    function executeWithdrawal(address market, uint256 minUsdc, uint256 execFee)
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

        IOlvRouter(olvRouter).sendWnt{value: execFee}(olvVault, execFee);
        IOlvRouter(olvRouter).sendTokens(olv, olvVault, amount);
        uint256 half = minUsdc / 2;
        key = IOlvRouter(olvRouter).createOlvWithdrawal(
            IOlvWithdrawalUtils.CreateOlvWithdrawalParams({
                addresses: IOlvWithdrawalUtils.CreateOlvWithdrawalParamsAddresses({
                    receiver: msg.sender,
                    callbackContract: address(this),
                    uiFeeReceiver: address(0),
                    market: market,
                    olv: olv,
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
        emit WithdrawalSubmitted(msg.sender, key, market, amount);
    }

    /// @notice Cancels a pending OLV withdrawal (by its owner anytime after exchange core expiry, or permissionlessly after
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
        address store = IOlvVaultHandlerStore(olvWithdrawalHandler).dataStore();
        bool listed = IOlvVaultDataStore(store).containsBytes32(keccak256(abi.encode("OLV_WITHDRAWAL_LIST")), key);
        uint256 olvBefore = IERC20(olv).balanceOf(address(this));
        if (listed) {
            IOlvRouter(olvRouter).cancelOlvWithdrawal(key);
        } else {
            if (msg.sender != emergencyAdmin) revert NoRequest();
            if (olvBefore < totalShares + amount) revert NoRequest();
        }
        uint256 olvAfter = IERC20(olv).balanceOf(address(this));
        delete feeRefundAccount[key];
        if (
            pendingWithdrawals[key] == account &&
            olvAfter >= totalShares + amount &&
            (!listed || olvAfter >= olvBefore + amount)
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

    /// @notice Emergency exit: the admin can only return an account's OLV to that account,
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

    /// @notice Permissionless once the delay passed; the OLV always goes to the account.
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
        IERC20(olv).safeTransfer(account, e.amount);
        emit EmergencyExecuted(account, e.amount);
    }

    /// @notice Locked OLV for an account, including an active withdrawal notice.
    function lockedBalance(address account) external view returns (uint256) {
        return shares[account] + requests[account].amount;
    }

    function afterOlvDepositExecution(
        bytes32 key,
        EventUtils.EventLogData memory,
        EventUtils.EventLogData memory eventData
    )
        external
        onlyInitialized
    {
        if (msg.sender != olvDepositHandler) revert NotHandler();
        PendingDeposit memory p = pendingDeposits[key];
        if (p.account == address(0)) return;
        if (pendingDepositKey == key) pendingDepositKey = bytes32(0);
        delete pendingDeposits[key];
        uint256 bal = IERC20(olv).balanceOf(address(this));
        uint256 avail = bal > totalShares ? bal - totalShares : 0;
        uint256 minted = eventData.uintItems.items.length > 0 ? eventData.uintItems.items[0].value : avail;
        if (minted > avail) minted = avail;
        if (minted == 0) return;
        shares[p.account] += minted;
        totalShares += minted;
        emit Locked(p.account, minted, false);
    }

    function afterOlvDepositCancellation(bytes32 key, EventUtils.EventLogData memory, EventUtils.EventLogData memory)
        external
        onlyInitialized
    {
        if (msg.sender != olvDepositHandler) revert NotHandler();
        PendingDeposit memory p = pendingDeposits[key];
        if (p.account == address(0)) return;
        if (pendingDepositKey == key) pendingDepositKey = bytes32(0);
        delete pendingDeposits[key];
        IERC20(usdc).safeTransfer(p.account, p.usdcAmount);
    }

    function afterOlvWithdrawalExecution(bytes32 key, EventUtils.EventLogData memory, EventUtils.EventLogData memory)
        external
        onlyInitialized
    {
        if (msg.sender != olvWithdrawalHandler) revert NotHandler();
        address account = pendingWithdrawals[key];
        if (account == address(0)) return;
        uint256 amount = pendingWithdrawalAmounts[key];
        delete pendingWithdrawals[key];
        delete pendingWithdrawalAmounts[key];
        delete pendingWithdrawalCreatedAt[key];
        emit Withdrawn(account, key, amount);
    }

    /// @dev The perpetual exchange core returns the OLV to this vault on cancellation; it is locked again with no new notice.
    function afterOlvWithdrawalCancellation(bytes32 key, EventUtils.EventLogData memory, EventUtils.EventLogData memory)
        external
        onlyInitialized
    {
        if (msg.sender != olvWithdrawalHandler) revert NotHandler();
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
        if (msg.sender != olvDepositHandler && msg.sender != olvWithdrawalHandler) revert NotHandler();
        address target = feeRefundAccount[key];
        delete feeRefundAccount[key];
        if (msg.value > 0 && target != address(0)) {
            (bool ok,) = target.call{value: msg.value}("");
            ok;
        }
    }

    receive() external payable {}
}
