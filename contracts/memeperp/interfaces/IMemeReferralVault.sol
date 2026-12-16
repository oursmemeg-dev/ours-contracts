// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice The meme-side referral rebate vault (MemeReferralVault).
interface IMemeReferralVault {
    function rebateOf(address trader, uint256 fee) external view returns (address referrer, uint256 rebate);
    function credit(address referrer, address trader, address asset, uint256 fee, uint256 amount)
        external
        payable
        returns (uint256);
}

/// @notice LaunchFactory surface the curve and the token read the vault from (zero = no meme referral rebates).
interface IReferralVaultSource {
    function referralVault() external view returns (address);
}
