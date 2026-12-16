// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

import "../../callback/IOrderCallbackReceiver.sol";

// Order callback for the perpetual exchange core. Reads eventData keys appended by the kernel: intItems "basePnlUsd",
// uintItems "increasedAtTime", uintItems "profitFeeAmount". Total callback budget 400,000 (paid by the user via the execution fee).
interface IMemePerpCallback is IOrderCallbackReceiver {
    event CallbackHandled(bytes32 indexed orderKey, address indexed market, address indexed account, int256 pnlUsdc, uint256 profitFeeUsdc, uint256 holdSeconds);
    // reason: 1 = not a registered market, 2 = not a decrease order, 3 = downstream call failed
    event CallbackSkipped(bytes32 indexed orderKey, uint8 reason);
}
