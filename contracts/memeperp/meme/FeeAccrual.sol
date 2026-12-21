// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {ProjectRegistry} from "../revenue/ProjectRegistry.sol";
import {IFeePool, IRevenueSource} from "../revenue/IRevenue.sol";

/// @notice Integration mixin for a modified curve or locker. No public accrual entry.
/// @dev Call _accrueRevenue at the actual trade; accounting never reads a new policy at sweep time.
abstract contract FeeAccrual is ReentrancyGuard, IRevenueSource {
    using SafeERC20 for IERC20;

    error RevenueUnauthorized();
    error RevenueInvalid();

    ProjectRegistry public revenueRegistry;
    mapping(address => mapping(address => mapping(uint64 => uint256))) public accruedRevenue;
    mapping(address => uint256) public reservedRevenue;

    event RevenueAccrued(address indexed project, address indexed asset, uint64 indexed version, uint256 amount);
    event RevenueSwept(address indexed project, address indexed asset, uint64 indexed version, uint256 amount);

    constructor(ProjectRegistry r) {
        revenueRegistry = r;
    }

    function _accrueRevenue(address project, address asset, uint256 amount) internal {
        if (
            !revenueRegistry.isFeeSource(project, address(this))
                || (asset != project && asset != revenueRegistry.quoteAsset(project))
        ) revert RevenueInvalid();
        uint64 v = revenueRegistry.currentVersion(project);
        accruedRevenue[project][asset][v] += amount;
        reservedRevenue[asset] += amount;
        emit RevenueAccrued(project, asset, v, amount);
    }

    /// @dev Callable after graduation too; no iteration over versions or projects.
    function sweepRevenue(address project, address asset, uint64 version) external nonReentrant {
        uint256 amount = accruedRevenue[project][asset][version];
        if (amount == 0) revert RevenueInvalid();
        accruedRevenue[project][asset][version] = 0;
        reservedRevenue[asset] -= amount;
        _beforeRevenueSweep(asset, amount);
        address pool = revenueRegistry.feePool();
        if (asset != address(0)) IERC20(asset).forceApprove(pool, amount);
        IFeePool(pool).creditFees{value: asset == address(0) ? amount : 0}(project, asset, version, amount);
        if (asset != address(0)) IERC20(asset).forceApprove(pool, 0);
        emit RevenueSwept(project, asset, version, amount);
    }

    /// @dev Curve adjusts its tracked balances here; the locker may use a no-op.
    function _beforeRevenueSweep(address asset, uint256 amount) internal virtual;
}
