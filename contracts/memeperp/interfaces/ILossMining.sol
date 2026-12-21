// SPDX-License-Identifier: GPL-2.0-or-later
// Loss mining interface: rewards paid out once per UTC day.
pragma solidity ^0.8.0;

struct MiningParams {
    uint16 yearRateBps;   // 5000: release 50% of the year-start reserve over the year, 1/365 of it per UTC day
    uint32 minHoldSeconds; // 600: closes held shorter than this record nothing
    // caps on one account's reward for one day, converted at TokenPool.twapE36(1800) when claimed; 0 = off
    // When both are 0, the day's budget is split purely by share of the day's recorded losses.
    uint16 rewardCapBps;  // e.g. 5000: at most 50% of the account's recorded loss that day
    uint16 feeCapBps;     // e.g. 10000: at most 1x the position fees the account paid on those losing closes
}

// Anti-farming limits of a LossMining implementation; each 0 = off.
struct MiningLimits {
    uint64 accountDayCapUsdc; // e.g. 50,000e6: at most this much net loss counts per account and UTC day
    uint64 minDayLossUsdc;    // e.g. 10,000e6: a day's budget is divided by at least this much loss
    uint16 vestDays;          // e.g. 15: a day's reward is released linearly over this many days after it ends
    address warden;           // MiningWarden: may void / restore unpaid account-days
}

interface ILossMining {
    // feeUsdc: the opening + closing position fees of the decreased size (USDC raw)
    event LossRecorded(address indexed account, bytes32 indexed positionKey, uint256 indexed day, uint256 lossUsdc, uint256 feeUsdc, uint256 holdSeconds);
    // reason: 1 = hold too short
    event LossIgnored(address indexed account, bytes32 indexed positionKey, uint256 lossUsdc, uint8 reason);
    // a day's budget is fixed when its first loss is recorded
    event DayOpened(uint256 indexed day, uint256 budget);
    event DaySettled(uint256 indexed day, uint256 lossUsdc, uint256 denominator, uint256 unallocatedReturned);
    event RewardClaimed(address indexed account, uint256 indexed day, uint256 tokens);
    event MiningClaimed(address indexed account, address indexed to, uint256 tokens);
    event YearRolled(uint256 indexed year, uint256 yearStartReserve, uint256 dailyRelease);

    // registry.callback() only, on decreases with a realized pnl (losses are weighted linearly by min(holdSeconds, 1h) / 1h;
    // profits are ignored). holdSeconds = close time - the position's size-weighted average increase time.
    // Must not revert on valid input; runs inside the callback's 150,000 gas stipend.
    function onRealizedPnl(address account, int256 pnlUsdc, uint256 holdSeconds, bytes32 positionKey, uint256 feeUsdc) external;

    // settles an ended day so unallocated / voided budget returns to the free reward pool while unclaimed user shares stay reserved
    function settleDay(uint256 day) external returns (uint256 unallocatedReturned);
    function settleDays(uint256[] calldata days_) external returns (uint256 totalReturned);
    function needsSync() external view returns (bool shouldSync, uint256 unsettledFrom, bool shouldRollPhase);
    function syncDaily(uint256 maxDays) external returns (uint256 totalReturned, bool phaseRolled);

    // claims every ended day not yet claimed (up to MAX_CLAIM days per call)
    function claim(address to) external returns (uint256 tokens);
    // locked: the estimate for today (not final until the day ends); claimable: ended days, at the current TWAP
    function pending(address account) external view returns (uint256 locked, uint256 claimable);

    function today() external view returns (uint256);
    function reserve() external view returns (uint256);
    function yearStartReserve() external view returns (uint256);
    function dailyRelease() external view returns (uint256);
    function dayInfo(uint256 day) external view returns (uint256 lossUsdc, uint256 budget);
    function accountDay(address account, uint256 day) external view returns (uint256 lossUsdc, uint256 feeUsdc, bool claimed);
    function rewardFor(address account, uint256 day) external view returns (uint256 tokens);
}
