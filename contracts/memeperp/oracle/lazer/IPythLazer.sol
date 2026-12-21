// SPDX-License-Identifier: GPL-2.0-or-later

pragma solidity ^0.8.0;

// @title IPythLazer
// @dev The two PythLazer (Pyth Pro) calls PythLazerProvider uses.
// Source: pyth-network/pyth-crosschain lazer/contracts/evm/src/PythLazer.sol
interface IPythLazer {
    // fee in wei that verifyUpdate requires, currently 0 on BSC testnet
    function verification_fee() external view returns (uint256);

    // checks the signature of an `evm` format update and that the signer is trusted; reverts otherwise.
    // Any excess over the fee is sent back to msg.sender.
    function verifyUpdate(bytes calldata update) external payable returns (bytes memory payload, address signer);
}
