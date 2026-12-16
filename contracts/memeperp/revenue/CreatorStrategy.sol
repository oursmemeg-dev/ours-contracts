// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {RevenueBase} from "./RevenueBase.sol";
import {ProjectRegistry} from "./ProjectRegistry.sol";

/// @notice Fixed per-project recipient; only that wallet can claim its income.
contract CreatorStrategy is RevenueBase {
    mapping(address => mapping(address => uint256)) public claimableIncome;

    event BudgetCollected(address indexed project, address indexed asset, address indexed recipient, uint256 amount);
    event IncomeClaimed(address indexed recipient, address indexed asset, uint256 amount);

    constructor(ProjectRegistry r) RevenueBase(r, "MemePerp CreatorStrategy") {}

    function validateConfig(address, address, bytes calldata config) external pure {
        if (config.length != 32 || abi.decode(config, (address)) == address(0)) revert Invalid();
    }

    // Anyone may move the fixed budget; _collectBudget still checks selection and pause state.
    function collectBudget(address project, address asset, uint64 version)
        external
        nonReentrant
        returns (uint256 amount)
    {
        amount = _collectBudget(project, asset, version);
        address recipient = abi.decode(registry.strategyConfig(project, address(this)), (address));
        // If SequencerVault is configured, asset is USDC, and auto-deposit is enabled for the recipient, deposit directly into SequencerVault on settlement.
        if (_trySendToVault(asset, recipient, amount)) {
            emit BudgetCollected(project, asset, recipient, amount);
            emit IncomeClaimed(recipient, asset, amount);
            return amount;
        }
        claimableIncome[recipient][asset] += amount;
        emit BudgetCollected(project, asset, recipient, amount);
    }

    function claimIncome(address asset) external nonReentrant returns (uint256 amount) {
        address recipient = _revenueSender();
        amount = claimableIncome[recipient][asset];
        if (amount == 0) revert Insufficient();
        claimableIncome[recipient][asset] = 0;
        _send(asset, recipient, amount);
        emit IncomeClaimed(recipient, asset, amount);
    }

    /// @notice Deposits accumulated USDC creator income directly into the caller's SequencerVault in a single transaction.
    function claimIncomeToVault(address asset) external nonReentrant returns (uint256 amount) {
        address recipient = _revenueSender();
        amount = claimableIncome[recipient][asset];
        if (amount == 0) revert Insufficient();
        claimableIncome[recipient][asset] = 0;
        _sendToVault(asset, recipient, amount);
        emit IncomeClaimed(recipient, asset, amount);
    }
}
