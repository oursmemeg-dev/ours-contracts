// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IFeePool} from "../IRevenue.sol";

interface IPlatformCredit {
    function credit(bytes32 version, address asset, uint256 amount) external payable;
    function feePool() external view returns (IFeePool);
    function receivers(bytes32 version) external view returns (address);
}

/// @notice Permanent per-version fee recipient. Its custody target is fixed at construction.
contract PlatformFeeReceiver is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error Invalid();
    error TransferMismatch();

    IPlatformCredit public immutable treasury;
    IFeePool public immutable feePool;
    bytes32 public immutable version;

    constructor(IPlatformCredit t, IFeePool pool, bytes32 v, address governance) Ownable() {
        if (
            address(t).code.length == 0 || address(pool).code.length == 0 || v == 0
                || address(t.feePool()) != address(pool)
        ) revert Invalid();
        treasury = t;
        feePool = pool;
        version = v;
        _transferOwnership(governance);
    }

    receive() external payable {}

    function renounceOwnership() public override onlyOwner {
        revert Invalid();
    }

    function collectFees(address asset) external nonReentrant returns (uint256 amount) {
        IPlatformCredit destination = treasury;
        uint256 before_ = asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
        amount = feePool.claimIncome(asset);
        uint256 after_ = asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
        if (amount == 0 || after_ - before_ != amount) revert TransferMismatch();
        if (asset == address(0)) {
            destination.credit{value: amount}(version, asset, amount);
        } else {
            IERC20(asset).forceApprove(address(destination), amount);
            destination.credit(version, asset, amount);
            IERC20(asset).forceApprove(address(destination), 0);
        }
        if ((asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this))) != before_) {
            revert TransferMismatch();
        }
    }
}
