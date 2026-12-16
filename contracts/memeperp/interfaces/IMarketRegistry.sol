// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

struct MarketModules {
    address perpMarket;  // Perpetual market token (OLP pool); the market id in this system
    address token;       // IMemeToken; address(0) for official markets
    address tokenPool;   // ITokenPool; address(0) for official markets
    address lossMining;  // ILossMining; address(0) for official markets
    address dividend;    // IDividendTracker; address(0) for official markets
    address distributor; // IRevenueDistributor (official markets have one too, without hold/buy)
    address dev;         // creator
    bool official;
}

// v2 launch modules kept out of MarketModules so the perp callback hot path stays compact.
struct LaunchModules {
    address curve;
    address pair;
    address migrator;
    address locker;
    address taxProcessor;
    address feeRouter;
    address quote;
    uint64 policyVersion;
}

interface IMarketRegistry {
    // returns an all-zero struct for unregistered markets (does not revert)
    function modules(address perpMarket) external view returns (MarketModules memory);
    function launchModules(address perpMarket) external view returns (LaunchModules memory);
    function isMarket(address perpMarket) external view returns (bool);
    function marketOfModule(address module) external view returns (address perpMarket); // 0 if unknown
    function callback() external view returns (address); // IMemePerpCallback
    function platformTreasury() external view returns (address);
    function usdc() external view returns (address);
}
