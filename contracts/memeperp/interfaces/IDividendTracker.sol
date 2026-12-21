// SPDX-License-Identifier: GPL-2.0-or-later
// Dividend tracker interface with holder-protection exclusion timelock functions.
pragma solidity ^0.8.0;

// Coin-second weighted dividends. Accounting only; holders claim. Every operation O(1).
interface IDividendTracker {
    event Excluded(address indexed account);
    event ExclusionQueued(address indexed account, uint64 effectiveAt);
    event DividendDistributed(uint256 indexed epoch, uint256 usdcAmount, uint256 totalCoinSeconds);
    event DividendClaimed(address indexed account, address indexed to, uint256 usdcAmount);

    function onBalanceChange(address from, address to, uint256 amount) external; // token only; before balances change
    function addExcluded(address account) external; // factory only; immediate. Market-creation exclusions use the constructor.
    function queueExcluded(address account) external; // dev only; effectiveAt = now + 7 days
    function applyExcluded(address account) external; // anyone, once effectiveAt is reached
    function exclusionEffectiveAt(address account) external view returns (uint64); // 0 if nothing is queued
    function isExcluded(address account) external view returns (bool);
    function eligibleSupply() external view returns (uint256);

    // this market's distributor only: transferFrom USDC, then close the current epoch
    function distribute(uint256 usdcAmount) external;

    function claimable(address account) external view returns (uint256 usdc);
    function claim(address to) external returns (uint256 usdc);
}
