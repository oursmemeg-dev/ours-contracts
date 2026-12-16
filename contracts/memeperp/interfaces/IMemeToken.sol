// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

// Fixed supply 1e9 * 1e18 minted to the factory at construction; no further minting; burnable.
// _beforeTokenTransfer must call IDividendTracker(dividendTracker).onBalanceChange(from, to, amount)
// before balances change; a tracker revert must revert the transfer.
interface IMemeToken is IERC20Metadata {
    function burn(uint256 amount) external;
    function dividendTracker() external view returns (address);
}
