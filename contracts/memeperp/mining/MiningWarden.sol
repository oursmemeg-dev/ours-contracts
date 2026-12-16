// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.29;
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

interface IWardedMining {
    function voidDay(address account, uint256 day) external;
    function restoreDay(address account, uint256 day) external;
    function onTokenSold(address account) external;
}

// The `warden` of every LossMining pool. The guardian (the risk service's key) voids the unpaid rewards
// of account-days it found to be farmed (a hedged pair, mirrored accounts); the tokens stay in the pool's reserve, so
// a stolen guardian key can delay rewards but not take them. Only the owner (the multisig) restores a voided day
// and replaces the guardian.
contract MiningWarden is Ownable2Step {
    address public guardian;

    event GuardianSet(address guardian);
    error WardenUnauthorized(address caller);
    error WardenLengthMismatch();

    constructor(address owner_, address guardian_) {
        _transferOwnership(owner_);
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    function setGuardian(address guardian_) external onlyOwner {
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    function voidDays(address mining, address[] calldata accounts, uint256[] calldata days_) external {
        if (msg.sender != guardian && msg.sender != owner()) revert WardenUnauthorized(msg.sender);
        if (accounts.length != days_.length) revert WardenLengthMismatch();
        for (uint256 i; i < accounts.length; ++i) IWardedMining(mining).voidDay(accounts[i], days_[i]);
    }

    function slashSoldAccounts(address mining, address[] calldata accounts) external {
        if (msg.sender != guardian && msg.sender != owner()) revert WardenUnauthorized(msg.sender);
        for (uint256 i; i < accounts.length; ++i) IWardedMining(mining).onTokenSold(accounts[i]);
    }

    function restoreDays(address mining, address[] calldata accounts, uint256[] calldata days_) external onlyOwner {
        if (accounts.length != days_.length) revert WardenLengthMismatch();
        for (uint256 i; i < accounts.length; ++i) IWardedMining(mining).restoreDay(accounts[i], days_[i]);
    }
}
