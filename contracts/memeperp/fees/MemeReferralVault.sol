// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IReferralStorage} from "../../referral/IReferralStorage.sol";

interface IRebateCurve {
    function token() external view returns (address);
    function pairToken() external view returns (address);
}

interface IRebateProjects {
    function curveOf(address token) external view returns (address);
    function sequencerVault() external view returns (address);
    function vaultAsset() external view returns (address);
}

interface IRebateSequencerVault {
    function depositFor(address token, uint256 amount, address account) external;
    function autoDepositDisabled(address account) external view returns (bool);
    function autoDepositOptIn(address account) external view returns (bool);
}

interface IRebateLaunchFactory {
    function registry() external view returns (address);
}

/// @notice On-chain referral rebates for the meme side (fixed 20% share of meme fees). A launch's
/// curve (curve fee) and its token (buy / sell / transfer tax after graduation) look up the trader's inviter in the same
/// ReferralStorage the perp markets use, send REBATE_BPS of the fee they just charged straight here and credit it to
/// the inviter, who claims it per asset (the curve's quote asset, or the meme itself for the tax).
/// @dev Only the factory's own launches can credit: a curve registered in the factory's ProjectRegistry (in its quote
/// asset) or a launched token (in itself). The caller first transfers the rebate in (or attaches it as value for the
/// native quote), then credits exactly that amount. The vault is tax-exempt on the meme, so neither a deposit made
/// by anyone else nor a caller-chosen claim may turn it into a tax-free forwarder: unsolicited deposits are never
/// credited to anyone.
contract MemeReferralVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    error Invalid();
    error Unauthorized();
    error TransferFailed();
    error NotSource();

    uint256 public constant BPS = 10_000;
    /// @notice Share of an invited trader's meme fee paid to the inviter (fixed at 20%).
    uint256 public constant REBATE_BPS = 2_000;
    /// @dev gas cap of the ReferralStorage read: a misbehaving storage must not make trades revert or run out of gas
    uint256 private constant LOOKUP_GAS = 50_000;

    IReferralStorage public immutable referralStorage;
    /// @notice the LaunchFactory whose curves and tokens may credit rebates
    address public immutable launchFactory;
    /// @notice that factory's ProjectRegistry (token => curve)
    IRebateProjects public immutable projects;

    /// @notice asset (address(0) = native) => amount owed to referrers and not yet claimed
    mapping(address => uint256) public accounted;
    /// @notice referrer => asset => claimable
    mapping(address => mapping(address => uint256)) public claimable;
    /// @notice referrer => asset => claimed so far
    mapping(address => mapping(address => uint256)) public claimed;

    event MemeReferralRebate(
        address indexed source, address indexed trader, address indexed referrer, address asset, uint256 fee, uint256 rebate
    );
    event MemeReferralClaimed(address indexed referrer, address indexed asset, address to, uint256 amount);
    event VaultCredited(address indexed referrer, address indexed asset, address indexed vault, uint256 amount);

    constructor(IReferralStorage referralStorage_, address launchFactory_) {
        if (address(referralStorage_).code.length == 0 || launchFactory_.code.length == 0) revert Invalid();
        referralStorage = referralStorage_;
        launchFactory = launchFactory_;
        projects = IRebateProjects(IRebateLaunchFactory(launchFactory_).registry());
    }

    receive() external payable {}

    /// @notice The trader's inviter (zero when none, when it is the trader itself, or when the lookup fails).
    function referrerOf(address trader) public view returns (address referrer) {
        if (trader == address(0)) return address(0);
        try referralStorage.getTraderReferralInfo{gas: LOOKUP_GAS}(trader) returns (bytes32, address a) {
            referrer = a == trader ? address(0) : a;
        } catch {}
    }

    /// @notice What the inviter of `trader` gets out of a `fee` the trader just paid. Never reverts.
    function rebateOf(address trader, uint256 fee) external view returns (address referrer, uint256 rebate) {
        if (fee == 0) return (address(0), 0);
        referrer = referrerOf(trader);
        if (referrer == address(0)) return (address(0), 0);
        rebate = Math.mulDiv(fee, REBATE_BPS, BPS);
        if (rebate == 0) referrer = address(0);
    }

    /// @notice Credits `amount` of `asset`, which the caller (a launch curve or token) has just sent here, to
    /// `referrer`. `trader` and `fee` are only reported.
    function credit(address referrer, address trader, address asset, uint256 fee, uint256 amount)
        external
        payable
        nonReentrant
        returns (uint256)
    {
        if (referrer == address(0)) revert Invalid();
        if (!isSource(msg.sender, asset)) revert NotSource();
        uint256 balance;
        if (asset == address(0)) {
            if (msg.value != amount) revert Invalid();
            balance = address(this).balance;
        } else {
            if (msg.value != 0) revert Invalid();
            balance = IERC20(asset).balanceOf(address(this));
        }
        // never more than what is actually here beyond what is owed already
        amount = Math.min(amount, balance - accounted[asset]);
        if (amount == 0) return 0;
        accounted[asset] += amount;
        claimable[referrer][asset] += amount;
        emit MemeReferralRebate(msg.sender, trader, referrer, asset, fee, amount);
        return amount;
    }

    /// @notice Whether `source` may credit rebates in `asset`: a token launched by the factory (in itself), or its
    /// curve (in the curve's quote asset).
    function isSource(address source, address asset) public view returns (bool) {
        if (source == asset) {
            try projects.curveOf(source) returns (address curve) {
                return curve != address(0);
            } catch {
                return false;
            }
        }
        if (source.code.length == 0) return false;
        try IRebateCurve(source).token() returns (address token) {
            try projects.curveOf(token) returns (address curve) {
                if (curve != source) return false;
            } catch {
                return false;
            }
        } catch {
            return false;
        }
        return IRebateCurve(source).pairToken() == asset;
    }

    /// @notice Pays the caller's rebates in `asset` to `to`.
    function claim(address asset, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert Invalid();
        amount = _pay(asset, to);
    }

    /// @notice Claims several assets at once (e.g. USDC from curves plus each meme's tax rebates).
    function claimMany(address[] calldata assets, address to) external nonReentrant returns (uint256[] memory amounts) {
        if (to == address(0)) revert Invalid();
        amounts = new uint256[](assets.length);
        for (uint256 i; i < assets.length; ++i) amounts[i] = _pay(assets[i], to);
    }

    /// @notice Claims the caller's spot referral rebates (configured USDC vault asset only) and deposits them directly into SequencerVault in a single transaction.
    function claimToVault(address asset) external nonReentrant returns (uint256 amount) {
        amount = _payToVault(msg.sender, asset, false);
    }

    /// @notice Permissionless sweep: deposits a referrer's accrued USDC spot referral rebates directly into their SequencerVault unless auto-deposit is disabled.
    function pushToVault(address referrer, address asset) external nonReentrant returns (uint256 amount) {
        if (referrer == address(0)) revert Invalid();
        amount = _payToVault(referrer, asset, true);
    }

    function _payToVault(address referrer, address asset, bool checkAutoOptIn) private returns (uint256 amount) {
        address vault = projects.sequencerVault();
        address vAsset = projects.vaultAsset();
        if (vault == address(0) || asset == address(0) || asset != vAsset) revert Invalid();
        if (checkAutoOptIn && !_canAutoDeposit(vault, referrer)) revert Unauthorized();
        amount = claimable[referrer][asset];
        if (amount == 0) return 0;
        claimable[referrer][asset] = 0;
        claimed[referrer][asset] += amount;
        accounted[asset] -= amount;
        uint256 beforeSelf = IERC20(asset).balanceOf(address(this));
        IERC20(asset).forceApprove(vault, amount);
        IRebateSequencerVault(vault).depositFor(asset, amount, referrer);
        IERC20(asset).forceApprove(vault, 0);
        if (IERC20(asset).balanceOf(address(this)) + amount != beforeSelf) revert TransferFailed();
        emit MemeReferralClaimed(referrer, asset, vault, amount);
        emit VaultCredited(referrer, asset, vault, amount);
    }

    function _isEoaOrEip7702(address account) private view returns (bool) {
        uint256 size = account.code.length;
        if (size == 0) return true;
        if (size != 23) return false;
        uint256 word;
        assembly ("memory-safe") {
            extcodecopy(account, 0, 0, 23)
            word := mload(0)
        }
        return word >> 232 == 0xef0100;
    }

    function _canAutoDeposit(address vault, address account) private view returns (bool) {
        if (account == address(0)) return false;
        if (!_isEoaOrEip7702(account)) {
            try IRebateSequencerVault(vault).autoDepositOptIn(account) returns (bool optedIn) {
                if (!optedIn) return false;
            } catch {
                return false;
            }
        }
        try IRebateSequencerVault(vault).autoDepositDisabled(account) returns (bool disabled) {
            return !disabled;
        } catch {
            return false;
        }
    }

    function _pay(address asset, address to) private returns (uint256 amount) {
        amount = claimable[msg.sender][asset];
        if (amount == 0) return 0;
        claimable[msg.sender][asset] = 0;
        claimed[msg.sender][asset] += amount;
        accounted[asset] -= amount;
        if (asset == address(0)) {
            (bool ok,) = payable(to).call{value: amount}("");
            if (!ok) revert TransferFailed();
        } else {
            IERC20(asset).safeTransfer(to, amount);
        }
        emit MemeReferralClaimed(msg.sender, asset, to, amount);
    }
}
