// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {PlatformTreasury} from "./PlatformTreasury.sol";

/// @notice Platform budget wallet: pulls its frozen treasury allocation and pays a fixed recipient.
abstract contract PlatformWalletBase is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error Invalid();
    error TransferMismatch();

    PlatformTreasury public immutable treasury;
    address public recipient;
    mapping(address => uint256) public budget;

    event RecipientUpdated(address indexed previousRecipient, address indexed newRecipient);
    event OperatingClaimed(address indexed asset, uint256 amount);
    event BudgetCollected(address indexed asset, uint256 amount);

    constructor(PlatformTreasury t, address payee) Ownable() {
        if (address(t).code.length == 0 || payee == address(0) || payee == address(this) || payee == address(t)) {
            revert Invalid();
        }
        treasury = t;
        recipient = payee;
        _transferOwnership(msg.sender);
    }

    receive() external payable {}

    function renounceOwnership() public override onlyOwner {
        revert Invalid();
    }

    function feePool() external view returns (address) {
        return address(treasury.feePool());
    }

    /// @notice Changes where all currently unpaid and future income of this wallet is sent.
    function setRecipient(address payee) external onlyOwner nonReentrant {
        if (payee == address(0) || payee == address(this) || payee == address(treasury)) revert Invalid();
        address previous = recipient;
        if (previous == payee) return;
        recipient = payee;
        emit RecipientUpdated(previous, payee);
    }

    function collectBudget(address asset) external nonReentrant returns (uint256 amount) {
        uint256 before_ = _balance(asset);
        amount = treasury.claimBudget(asset);
        if (_balance(asset) != before_ + amount) revert TransferMismatch();
        budget[asset] += amount;
        emit BudgetCollected(asset, amount);
    }

    /// @notice Anyone can trigger a payout to the fixed recipient, never to the caller.
    function claimOperating(address asset) external nonReentrant {
        if (treasury.strategyPaused(address(this))) revert Invalid();
        uint256 amount = budget[asset];
        if (amount == 0) return;
        budget[asset] = 0;
        _sendExact(asset, recipient, amount);
        emit OperatingClaimed(asset, amount);
    }

    function _balance(address asset) internal view returns (uint256) {
        return asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
    }

    function _sendExact(address asset, address to, uint256 amount) internal {
        uint256 before_ = _balance(asset);
        if (asset == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferMismatch();
        } else {
            uint256 receiverBefore = IERC20(asset).balanceOf(to);
            IERC20(asset).safeTransfer(to, amount);
            if (IERC20(asset).balanceOf(to) != receiverBefore + amount) revert TransferMismatch();
        }
        if (_balance(asset) + amount != before_) revert TransferMismatch();
    }
}

/// @notice 16% liquidity bucket destination.
contract PlatformLiquidity is PlatformWalletBase {
    constructor(PlatformTreasury t, address payee) PlatformWalletBase(t, payee) {}
}

/// @notice 16% reward bucket destination.
contract PlatformReward is PlatformWalletBase {
    constructor(PlatformTreasury t, address payee) PlatformWalletBase(t, payee) {}
}

/// @notice 20% operating bucket destination.
contract PlatformOperating is PlatformWalletBase {
    constructor(PlatformTreasury t, address payee) PlatformWalletBase(t, payee) {}
}
