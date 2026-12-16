// SPDX-License-Identifier: BUSL-1.1

pragma solidity ^0.8.0;

import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "../../data/Keys.sol";

interface IConfigSetBool {
    function setBool(bytes32 baseKey, bytes memory data, bool value) external;
}

interface IGaslessPause {
    function setPaused(bool _paused) external;
}

// On mainnet CONFIG_KEEPER sits with the ConfigTimelockController, so every config change
// waits out the timelock. Pausing must not wait, so this contract also holds CONFIG_KEEPER but can only ever touch a
// *_FEATURE_DISABLED flag (never IS_MARKET_DISABLED, which would also stop liquidations).
// Two-tier pause: guardians (e.g. the risk service's key) can only stop what adds risk:
// opening, swapping, depositing, shifting. Whatever lets users leave (decrease orders, order updates, withdrawals) can
// only be paused by the owner (the platform multisig), so a leaked guardian key cannot lock users in. The owner can
// also clear a pause flag at once instead of waiting 48h for the timelock; it can never set any other key.
contract EmergencyPauser is Ownable2Step {
    IConfigSetBool public immutable config;
    mapping(address => bool) public guardians;

    event GuardianSet(address indexed account, bool enabled);
    event Paused(address indexed by, bytes32 indexed baseKey, bytes data);
    event Unpaused(address indexed by, bytes32 indexed baseKey, bytes data);
    event GaslessPaused(address indexed by, address indexed gaslessOrders, bool paused);

    error EmergencyPauserNotGuardian(address caller);
    error EmergencyPauserKeyNotAllowed(bytes32 baseKey);
    error EmergencyPauserOwnerOnly(bytes32 baseKey);
    error EmergencyPauserInvalidTarget(address target);

    constructor(IConfigSetBool _config, address owner_) {
        config = _config;
        _transferOwnership(owner_);
    }

    function setGuardian(address account, bool enabled) external onlyOwner {
        guardians[account] = enabled;
        emit GuardianSet(account, enabled);
    }

    function pause(bytes32[] calldata baseKeys, bytes[] calldata data) external {
        bool isOwner = msg.sender == owner();
        if (!isOwner && !guardians[msg.sender]) revert EmergencyPauserNotGuardian(msg.sender);
        if (baseKeys.length != data.length) revert EmergencyPauserKeyNotAllowed(bytes32(0));
        for (uint256 i; i < baseKeys.length; ++i) {
            if (!isPauseKey(baseKeys[i])) revert EmergencyPauserKeyNotAllowed(baseKeys[i]);
            if (_isLiquidation(baseKeys[i], data[i])) revert EmergencyPauserKeyNotAllowed(baseKeys[i]);
            if (!isOwner && !isGuardianKey(baseKeys[i], data[i])) revert EmergencyPauserOwnerOnly(baseKeys[i]);
            config.setBool(baseKeys[i], data[i], true);
            emit Paused(msg.sender, baseKeys[i], data[i]);
        }
    }

    // clears pause flags without the timelock; the owner only, and only the flags pause() can set
    function unpause(bytes32[] calldata baseKeys, bytes[] calldata data) external onlyOwner {
        if (baseKeys.length != data.length) revert EmergencyPauserKeyNotAllowed(bytes32(0));
        for (uint256 i; i < baseKeys.length; ++i) {
            if (!isPauseKey(baseKeys[i])) revert EmergencyPauserKeyNotAllowed(baseKeys[i]);
            config.setBool(baseKeys[i], data[i], false);
            emit Unpaused(msg.sender, baseKeys[i], data[i]);
        }
    }

    // lets the owner (multisig) toggle GaslessOrders pause immediately without waiting out the 48h timelock
    function pauseGasless(address gaslessOrders, bool paused) external onlyOwner {
        if (gaslessOrders.code.length == 0) revert EmergencyPauserInvalidTarget(gaslessOrders);
        IGaslessPause(gaslessOrders).setPaused(paused);
        emit GaslessPaused(msg.sender, gaslessOrders, paused);
    }

    function _isLiquidation(bytes32 k, bytes calldata data) private pure returns (bool) {
        if (k != Keys.CREATE_ORDER_FEATURE_DISABLED && k != Keys.EXECUTE_ORDER_FEATURE_DISABLED) return false;
        if (data.length != 64) return false;
        (, uint256 orderType) = abi.decode(data, (address, uint256));
        return orderType == 7;
    }

    // what a guardian may pause: flags that only stop new risk. Order flags must name a swap / increase order type
    // (Order.OrderType 0,1 swaps; 2,3,8 increases); decrease orders (4,5,6) and any other encoding are the owner's.
    function isGuardianKey(bytes32 k, bytes calldata data) public pure returns (bool) {
        if (k == Keys.CREATE_ORDER_FEATURE_DISABLED || k == Keys.EXECUTE_ORDER_FEATURE_DISABLED) {
            if (data.length != 64) return false;
            (, uint256 orderType) = abi.decode(data, (address, uint256));
            return orderType <= 3 || orderType == 8;
        }
        return k == Keys.CREATE_DEPOSIT_FEATURE_DISABLED || k == Keys.EXECUTE_DEPOSIT_FEATURE_DISABLED
            || k == Keys.CREATE_SHIFT_FEATURE_DISABLED || k == Keys.EXECUTE_SHIFT_FEATURE_DISABLED
            || k == Keys.CREATE_OLV_DEPOSIT_FEATURE_DISABLED || k == Keys.EXECUTE_OLV_DEPOSIT_FEATURE_DISABLED
            || k == Keys.CREATE_OLV_SHIFT_FEATURE_DISABLED || k == Keys.EXECUTE_OLV_SHIFT_FEATURE_DISABLED
            || k == Keys.JIT_FEATURE_DISABLED;
    }

    function isPauseKey(bytes32 k) public pure returns (bool) {
        // not IS_MARKET_DISABLED: a disabled market also rejects liquidations and ADL (validatePositionMarket)
        return k == Keys.CREATE_ORDER_FEATURE_DISABLED || k == Keys.EXECUTE_ORDER_FEATURE_DISABLED
            || k == Keys.UPDATE_ORDER_FEATURE_DISABLED // never ADL or liquidations: they protect the pool
            || k == Keys.CREATE_DEPOSIT_FEATURE_DISABLED || k == Keys.EXECUTE_DEPOSIT_FEATURE_DISABLED
            || k == Keys.CREATE_WITHDRAWAL_FEATURE_DISABLED || k == Keys.EXECUTE_WITHDRAWAL_FEATURE_DISABLED
            || k == Keys.EXECUTE_ATOMIC_WITHDRAWAL_FEATURE_DISABLED
            || k == Keys.CREATE_SHIFT_FEATURE_DISABLED || k == Keys.EXECUTE_SHIFT_FEATURE_DISABLED
            || k == Keys.CREATE_OLV_DEPOSIT_FEATURE_DISABLED || k == Keys.EXECUTE_OLV_DEPOSIT_FEATURE_DISABLED
            || k == Keys.CREATE_OLV_WITHDRAWAL_FEATURE_DISABLED || k == Keys.EXECUTE_OLV_WITHDRAWAL_FEATURE_DISABLED
            || k == Keys.CREATE_OLV_SHIFT_FEATURE_DISABLED || k == Keys.EXECUTE_OLV_SHIFT_FEATURE_DISABLED
            || k == Keys.JIT_FEATURE_DISABLED || k == Keys.GASLESS_FEATURE_DISABLED
            || k == Keys.SUBACCOUNT_FEATURE_DISABLED;
    }
}
