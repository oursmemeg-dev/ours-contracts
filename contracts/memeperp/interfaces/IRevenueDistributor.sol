// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

struct Split {
    uint16 refBps;  // referral share of market revenue, 0-4000, default 1000
    uint16 lpBps;   // the four below split the remainder and sum to 10000
    uint16 devBps;
    uint16 holdBps; // 0 for official markets
    uint16 buyBps;  // 0 for official markets
}

interface IRevenueDistributor {
    event ProfitFeeRecorded(address indexed trader, address indexed referrer, uint256 feeUsdc);
    event RevenueCollected(uint256 total, uint256 platform, uint256 referral, uint256 lp, uint256 dev, uint256 hold, uint256 buy);
    event DividendTriggered(uint256 usdc);
    event BuybackExecuted(uint256 usdcSpent, uint256 tokensBurned, uint256 twapPrice);
    event SplitQueued(Split s, uint64 effectiveAt);
    event SplitApplied(Split s);
    event AutoIntervalSet(uint8 hours_);
    event DevClaimed(address indexed to, uint256 usdc);
    event ReferralClaimed(address indexed referrer, address indexed to, uint256 usdc);

    // registry.callback() only; referrer == 0 means no referrer. Gas <= 80,000.
    function onProfitFee(address trader, address referrer, uint256 feeUsdc) external;

    function collect() external returns (uint256 totalUsdc);
    function distributeDividend() external returns (uint256 usdc);
    function buyback() external returns (uint256 usdcSpent, uint256 tokensBurned);

    function pendingRevenue() external view returns (uint256 usdc);
    function dividendPool() external view returns (uint256);
    function buybackPool() external view returns (uint256);
    function lastRun() external view returns (uint64 collectAt, uint64 dividendAt, uint64 buybackAt);
    function autoIntervalHours() external view returns (uint8);
    function isDue() external view returns (bool collectDue, bool dividendDue, bool buybackDue);

    function split() external view returns (Split memory);
    function queueSplit(Split calldata s) external;
    function applySplit() external;
    function setAutoInterval(uint8 hours_) external;

    function claimDev(address to) external returns (uint256);
    function claimReferral(address to) external returns (uint256);
    function referralClaimable(address referrer) external view returns (uint256);
    function devClaimable() external view returns (uint256);
}

// Implemented on the perpetual exchange core side. Only this market's distributor may call.
interface IFeeSource {
    function pull(address perpMarket) external returns (uint256 usdc);
    function pending(address perpMarket) external view returns (uint256 usdc);
}

interface IPoolDonator {
    function donate(address perpMarket, uint256 usdc) external; // distributor approves first
}
