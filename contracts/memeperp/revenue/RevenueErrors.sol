// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.20;
error NotCallback();
error NotDev();
error NotOwner();
error BadSplit();
error BadInterval();
error TooEarly();
error NotReady(uint64 effectiveAt);
error NothingQueued();
error ZeroAddress();
error SlippageTooHigh();
error BadParams();
error UnknownMarket();
