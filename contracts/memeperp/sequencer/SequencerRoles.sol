// SPDX-License-Identifier: GPL-2.0-or-later

pragma solidity ^0.8.0;

// Roles of the sequenced (batched) market order path.
library SequencerRoles {
    // signs order receipts and batch headers (the sequencer service key)
    bytes32 public constant SEQUENCER_SIGNER = keccak256(abi.encode("SEQUENCER_SIGNER"));
    // co-signs instant vault withdrawals: a separate key, so a leak of either one does not give the other's power
    bytes32 public constant WITHDRAW_SIGNER = keccak256(abi.encode("WITHDRAW_SIGNER"));
    // sends settleBatch transactions (the settler service)
    bytes32 public constant SETTLEMENT_KEEPER = keccak256(abi.encode("SETTLEMENT_KEEPER"));
}
