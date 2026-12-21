// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {BondingCurveMath} from "../libraries/BondingCurveMath.sol";
import {ILaunchFactoryGraduation} from "../interfaces/ILaunchFactory.sol";
import {ProjectRegistry} from "../revenue/ProjectRegistry.sol";
import {FeeAccrual} from "./FeeAccrual.sol";
import {IMemeReferralVault, IReferralVaultSource} from "../interfaces/IMemeReferralVault.sol";
import {IChannelRebateVault, IChannelVaultProjectRegistry} from "../interfaces/IChannelRebateVault.sol";

/// @notice Reference bonding curve. Reserves exclude versioned revenue; graduation leaves unpaid fees here.
contract CurvePool is FeeAccrual {
    using SafeERC20 for IERC20;

    uint256 private constant BASIS_POINTS = 10000;

    error CurveGraduated();
    error ZeroAmount();
    error ZeroAddress();
    error NotFactory();
    error AlreadyInitialized();
    error NotInitialized();
    error InvalidLaunchEconomics();
    error SlippageExceeded(uint256 actual, uint256 minimum);
    error TransferFailed();
    error UnexpectedNativeValue();
    error AlreadyGraduated();
    error NotReadyToGraduate();
    error InvalidFeePolicy();
    error RescueExceedsAvailable();
    error InvalidSeed();

    event CurveBuy(address indexed buyer, address indexed recipient, uint256 quoteIn, uint256 tokensOut, uint256 fee);
    event CurveSell(address indexed seller, address indexed recipient, uint256 tokensIn, uint256 quoteOut, uint256 fee);
    event CurveBuyRefunded(address indexed buyer, uint256 refund);
    event CurveCompleted(address recipient, uint256 quoteOut, uint256 tokenOut);
    event ExcessTokensTransferred(address indexed recipient, uint256 amount);
    event Initialized(address token);
    event AutoGraduationFailed(address indexed token, uint256 gasRemaining);
    event Rescued(address indexed asset, address indexed to, uint256 amount);

    address public token;
    // Set once in configure, no setters. Storage instead of immutables so LaunchDeployer deploys each
    // launch's curve as an EIP-1167 clone: a full deployment cost ~1.8M gas of every launch and helped push
    // createMarket past the 16,777,216 per-transaction gas cap on BSC.
    address public pairToken;
    address public factory;
    uint256 public phantomQuote;
    uint256 public feeBps;
    uint256 public graduationThreshold;

    uint256 public trackedQuote;
    uint256 public trackedTokens;
    bool public graduated;
    uint256 public reservedTokens;
    uint256 public launchSupply;
    uint256 public launchedAt;

    modifier onlyFactory() {
        if (msg.sender != factory) revert NotFactory();
        _;
    }

    modifier onlyInitialized() {
        if (token == address(0)) revert NotInitialized();
        _;
    }

    /// @dev The implementation is locked: its factory is itself, so it can be neither configured nor initialized.
    constructor() FeeAccrual(ProjectRegistry(address(0))) {
        factory = address(this);
    }

    /// @notice One-time setup of a clone; LaunchDeployer clones and configures in the same call.
    function configure(
        address quote,
        address factory_,
        ProjectRegistry registry,
        uint256 phantom,
        uint256 fee,
        uint256 threshold
    ) external {
        if (factory != address(0)) revert AlreadyInitialized();
        if (factory_ == address(0) || address(registry) == address(0)) {
            revert ZeroAddress();
        }
        if (quote != address(0) && quote.code.length == 0) revert ZeroAddress();
        if (fee > 1000 || phantom == 0 || threshold == 0) revert InvalidFeePolicy();
        revenueRegistry = registry;
        pairToken = quote;
        factory = factory_;
        phantomQuote = phantom;
        feeBps = fee;
        graduationThreshold = threshold;
    }

    function quoteFeeBalance() external view returns (uint256) {
        return reservedRevenue[pairToken];
    }

    function _accrueFees(uint256 fee) private {
        if (fee != 0) _accrueRevenue(token, pairToken, fee);
    }

    /// @dev Share of `fee` owed to the trader's inviter (fixed 20% meme referral rebate), read from the
    /// launch factory's MemeReferralVault. Zero when no vault is set, the trader has no inviter, or any read fails.
    function _rebateOf(address trader, uint256 fee) private view returns (address vault, address referrer, uint256 rebate) {
        if (fee == 0 || factory.code.length == 0) return (address(0), address(0), 0);
        try IReferralVaultSource(factory).referralVault{gas: 30_000}() returns (address v) {
            vault = v;
        } catch {
            return (address(0), address(0), 0);
        }
        if (vault == address(0)) return (address(0), address(0), 0);
        try IMemeReferralVault(vault).rebateOf{gas: 100_000}(trader, fee) returns (address r, uint256 amount) {
            if (r != address(0) && amount != 0 && amount <= fee) return (vault, r, amount);
        } catch {}
        return (address(0), address(0), 0);
    }

    /// @dev Moves the rebate (already left out of tracked reserves and accrued revenue) to the vault for `referrer`.
    function _payRebate(address vault, address referrer, address trader, uint256 rebate, uint256 fee) private {
        if (pairToken == address(0)) {
            IMemeReferralVault(vault).credit{value: rebate}(referrer, trader, address(0), fee, rebate);
        } else {
            IERC20(pairToken).safeTransfer(vault, rebate);
            IMemeReferralVault(vault).credit(referrer, trader, pairToken, fee, rebate);
        }
    }

    function _channelVault() private view returns (address chVault) {
        try IChannelVaultProjectRegistry(address(revenueRegistry)).channelRebateVault{gas: 30_000}() returns (address v) {
            chVault = v;
        } catch {}
    }

    function _channelRebateOf(address trader, bytes32 channelTag, uint256 fee, uint256 refRebate)
        private
        view
        returns (address chVault, uint256 chRebate)
    {
        if (fee == 0 || refRebate >= fee) return (address(0), 0);
        chVault = _channelVault();
        if (chVault == address(0)) return (address(0), 0);
        // Cap combined referral + channel rebate at <= 50% of gross curve fee so project/platform share remains >= 50%.
        uint256 maxCombined = fee / 2;
        if (refRebate >= maxCombined) return (address(0), 0);
        uint16 maxRoomBps = uint16(((maxCombined - refRebate) * BASIS_POINTS) / fee);
        if (maxRoomBps == 0) return (address(0), 0);
        try IChannelRebateVault(chVault).quoteCurveRebate{gas: 100_000}(token, trader, channelTag, fee, maxRoomBps)
        returns (uint256 amount) {
            if (amount != 0 && refRebate + amount <= maxCombined) {
                return (chVault, amount);
            }
        } catch {}
        return (address(0), 0);
    }

    function _payChannelRebate(
        address chVault,
        address trader,
        bytes32 channelTag,
        uint256 chRebate,
        uint256 fee,
        uint16 maxRoomBps
    ) private {
        if (pairToken == address(0)) {
            IChannelRebateVault(chVault).accrueCurveFee{value: chRebate}(
                token,
                trader,
                channelTag,
                address(0),
                fee,
                maxRoomBps
            );
        } else {
            IERC20(pairToken).safeTransfer(chVault, chRebate);
            IChannelRebateVault(chVault).accrueCurveFee(token, trader, channelTag, pairToken, fee, maxRoomBps);
        }
    }

    function _beforeRevenueSweep(address asset, uint256 amount) internal override {
        if (asset != pairToken) revert InvalidFeePolicy();
        trackedQuote -= amount;
        address chVault = _channelVault();
        if (chVault != address(0)) {
            try IChannelRebateVault(chVault).flushSource(asset) {} catch {}
        }
    }

    /// @notice Hands the graduation quote and only the token amount that keeps the new pool's opening price at the
    /// curve's terminal price to `recipient`; the virtual-reserve remainder goes to `excessRecipient` (the factory
    /// locks it permanently). Seeding the whole remainder would drop the price by phantom/(phantom+threshold).
    function graduate(address recipient, address excessRecipient)
        external
        nonReentrant
        onlyFactory
        returns (uint256 quoteOut, uint256 tokenOut)
    {
        if (graduated) revert AlreadyGraduated();
        if (recipient == address(0)) revert ZeroAddress();
        if (!readyToGraduate()) revert NotReadyToGraduate();
        graduated = true;
        quoteOut = realQuoteReserve();
        trackedQuote -= quoteOut;
        uint256 total = trackedTokens;
        tokenOut = Math.mulDiv(total, quoteOut, phantomQuote + quoteOut);
        if (tokenOut == 0) revert InvalidSeed();
        uint256 excess = total - tokenOut;
        trackedTokens = 0;
        _sendQuote(recipient, quoteOut);
        IERC20(token).safeTransfer(recipient, tokenOut);
        if (excess != 0) {
            if (excessRecipient == address(0)) revert ZeroAddress();
            IERC20(token).safeTransfer(excessRecipient, excess);
            emit ExcessTokensTransferred(excessRecipient, excess);
        }
        emit CurveCompleted(recipient, quoteOut, tokenOut);
    }

    function initialize(address token_) external onlyFactory {
        if (token != address(0)) revert AlreadyInitialized();
        if (token_ == address(0)) revert ZeroAddress();
        token = token_;

        uint256 supply = IERC20(token_).totalSupply();
        uint256 reserved = Math.mulDiv(supply, phantomQuote, phantomQuote + graduationThreshold);
        // A launch whose allocation rounds away has nothing to seed its pool with.
        if (reserved == 0 || reserved >= supply) revert InvalidLaunchEconomics();
        reservedTokens = reserved;
        launchSupply = supply;
        launchedAt = block.timestamp;
        trackedTokens = IERC20(token_).balanceOf(address(this));

        emit Initialized(token_);
    }

    function sellableTokens() public view returns (uint256) {
        uint256 tracked = trackedTokens;
        return tracked > reservedTokens ? tracked - reservedTokens : 0;
    }

    function getReserves() public view returns (uint256 quoteReserve_, uint256 tokenReserve_) {
        quoteReserve_ = phantomQuote + trackedQuote - reservedRevenue[pairToken];
        tokenReserve_ = trackedTokens;
    }

    function quoteReserve() external view returns (uint256 quoteReserve_) {
        (quoteReserve_,) = getReserves();
    }

    function realQuoteReserve() public view returns (uint256) {
        return trackedQuote - reservedRevenue[pairToken];
    }

    function tokenReserve() external view returns (uint256 tokenReserve_) {
        (, tokenReserve_) = getReserves();
    }

    function readyToGraduate() public view returns (bool) {
        if (graduated) return false;
        return sellableTokens() == 0;
    }

    function buy(uint256 quoteIn, uint256 minTokensOut, address recipient)
        external
        payable
        onlyInitialized
        returns (uint256 tokensOut)
    {
        return _buyWithChannel(quoteIn, minTokensOut, recipient, bytes32(0));
    }

    function buyWithChannel(uint256 quoteIn, uint256 minTokensOut, address recipient, bytes32 channelTag)
        external
        payable
        onlyInitialized
        returns (uint256 tokensOut)
    {
        return _buyWithChannel(quoteIn, minTokensOut, recipient, channelTag);
    }

    function _buyWithChannel(uint256 quoteIn, uint256 minTokensOut, address recipient, bytes32 channelTag)
        private
        returns (uint256 tokensOut)
    {
        uint256 refund;
        (refund, tokensOut) = _buyCore(quoteIn, minTokensOut, recipient, channelTag);
        // During LaunchFactory.launch(), the factory handles graduation after mining split (and holds nonReentrant).
        if (msg.sender != factory) _tryAutoGraduate();
        if (refund != 0) _refundNative(msg.sender, refund);
    }

    function _buyCore(uint256 quoteIn, uint256 minTokensOut, address recipient, bytes32 channelTag)
        private
        nonReentrant
        returns (uint256 refund, uint256 tokensOut)
    {
        if (graduated) revert CurveGraduated();
        if (recipient == address(0)) revert ZeroAddress();
        if (quoteIn == 0) revert ZeroAmount();
        if (pairToken == address(0)) {
            if (msg.value != quoteIn) revert UnexpectedNativeValue();
        } else if (msg.value != 0) {
            revert UnexpectedNativeValue();
        }

        (uint256 quoteReserveBefore, uint256 tokenReserveBefore) = getReserves();
        uint256 received = quoteIn;
        uint256 spent = received;
        uint256 fee = (spent * feeBps) / BASIS_POINTS;
        tokensOut = BondingCurveMath.getAmountOut(spent - fee, quoteReserveBefore, tokenReserveBefore, 0);

        uint256 sellable = tokenReserveBefore > reservedTokens ? tokenReserveBefore - reservedTokens : 0;
        if (sellable == 0) revert CurveGraduated();

        if (tokensOut > sellable) {
            tokensOut = sellable;
            // Price the clamped fill from the token side, then gross the result back up.
            uint256 net = BondingCurveMath.getAmountIn(sellable, quoteReserveBefore, tokenReserveBefore, 0);
            spent = Math.min(
                Math.mulDiv(net, BASIS_POINTS, BASIS_POINTS - feeBps, Math.Rounding.Up),
                received
            );
            fee = (spent * feeBps) / BASIS_POINTS;
        }

        // Price bound rather than quantity bound, so a partial fill honours the caller's terms.
        if (spent * minTokensOut > received * tokensOut) revert SlippageExceeded(tokensOut, minTokensOut);

        // Pull only what the fill actually spends: a clamped buy no longer consumes the caller's full approval.
        if (pairToken != address(0)) {
            IERC20 quote = IERC20(pairToken);
            uint256 balanceBefore = quote.balanceOf(address(this));
            quote.safeTransferFrom(msg.sender, address(this), spent);
            if (quote.balanceOf(address(this)) - balanceBefore != spent) revert InvalidFeePolicy();
        }
        if (graduated) revert CurveGraduated();

        (address vault, address referrer, uint256 rebate) = _rebateOf(msg.sender, fee);
        (address chVault, uint256 chRebate) = _channelRebateOf(msg.sender, channelTag, fee, rebate);
        uint256 totalRebates = rebate + chRebate;
        _accrueFees(fee - totalRebates);
        trackedQuote += spent - totalRebates;
        trackedTokens -= tokensOut;
        IERC20(token).safeTransfer(recipient, tokensOut);
        if (rebate != 0) _payRebate(vault, referrer, msg.sender, rebate, fee);
        if (chRebate != 0) {
            uint16 maxRoomBps = uint16((((fee / 2) - rebate) * BASIS_POINTS) / fee);
            _payChannelRebate(chVault, msg.sender, channelTag, chRebate, fee, maxRoomBps);
        }

        if (pairToken == address(0)) {
            refund = received - spent;
        }
        emit CurveBuy(msg.sender, recipient, spent, tokensOut, fee);
    }

    function _refundNative(address buyer, uint256 refund) private nonReentrant {
        emit CurveBuyRefunded(buyer, refund);
        _sendQuote(buyer, refund);
    }

    function sell(uint256 tokensIn, uint256 minQuoteOut, address recipient)
        external
        onlyInitialized
        returns (uint256 quoteOut)
    {
        return _sellCore(tokensIn, minQuoteOut, recipient, bytes32(0));
    }

    function sellWithChannel(uint256 tokensIn, uint256 minQuoteOut, address recipient, bytes32 channelTag)
        external
        onlyInitialized
        returns (uint256 quoteOut)
    {
        return _sellCore(tokensIn, minQuoteOut, recipient, channelTag);
    }

    function _sellCore(uint256 tokensIn, uint256 minQuoteOut, address recipient, bytes32 channelTag)
        private
        nonReentrant
        returns (uint256 quoteOut)
    {
        if (graduated || readyToGraduate()) revert CurveGraduated();
        if (tokensIn == 0) revert ZeroAmount();
        if (recipient == address(0)) revert ZeroAddress();

        (uint256 quoteReserveBefore, uint256 tokenReserveBefore) = getReserves();
        IERC20(token).safeTransferFrom(msg.sender, address(this), tokensIn);

        uint256 grossQuoteOut = BondingCurveMath.getAmountOut(tokensIn, tokenReserveBefore, quoteReserveBefore, 0);
        uint256 fee = (grossQuoteOut * feeBps) / BASIS_POINTS;
        quoteOut = grossQuoteOut - fee;
        if (quoteOut < minQuoteOut) revert SlippageExceeded(quoteOut, minQuoteOut);

        (address vault, address referrer, uint256 rebate) = _rebateOf(msg.sender, fee);
        (address chVault, uint256 chRebate) = _channelRebateOf(msg.sender, channelTag, fee, rebate);
        uint256 totalRebates = rebate + chRebate;
        _accrueFees(fee - totalRebates);
        trackedQuote -= quoteOut + totalRebates;
        trackedTokens += tokensIn;
        _sendQuote(recipient, quoteOut);
        if (rebate != 0) _payRebate(vault, referrer, msg.sender, rebate, fee);
        if (chRebate != 0) {
            uint16 maxRoomBps = uint16((((fee / 2) - rebate) * BASIS_POINTS) / fee);
            _payChannelRebate(chVault, msg.sender, channelTag, chRebate, fee, maxRoomBps);
        }

        emit CurveSell(msg.sender, recipient, tokensIn, quoteOut, fee);
    }

    /// @notice Recovers assets that nobody accounted for (direct donations). Tracked reserves and fees are untouchable.
    function rescue(address asset, address to, uint256 amount) external onlyFactory {
        if (asset != token && asset != pairToken && !(pairToken == address(0) && asset == address(0))) {
            revert InvalidFeePolicy();
        }
        uint256 available;
        if (asset == token) {
            available = IERC20(token).balanceOf(address(this)) - trackedTokens;
        } else {
            uint256 balance = pairToken == address(0) ? address(this).balance : IERC20(pairToken).balanceOf(address(this));
            available = balance - trackedQuote;
        }
        if (amount > available) revert RescueExceedsAvailable();
        if (asset == address(0)) {
            (bool sent,) = payable(to).call{value: amount}("");
            if (!sent) revert TransferFailed();
        } else {
            IERC20(asset).safeTransfer(to, amount);
        }
        emit Rescued(asset, to, amount);
    }

    function _sendQuote(address recipient, uint256 amount) private {
        if (amount == 0) return;
        if (pairToken == address(0)) {
            (bool sent,) = payable(recipient).call{value: amount}("");
            if (!sent) revert TransferFailed();
            return;
        }
        IERC20(pairToken).safeTransfer(recipient, amount);
    }

    function _tryAutoGraduate() private {
        if (readyToGraduate()) {
            try ILaunchFactoryGraduation(factory).graduate(token) {}
            catch {
                uint256 gasRemaining = gasleft();
                emit AutoGraduationFailed(token, gasRemaining);
                if (gasleft() > 60_000) {
                    try ILaunchFactoryGraduation(factory).reportAutoGraduationFailed{gas: 30_000}(token, gasRemaining) {}
                    catch {}
                }
            }
        }
    }
}
