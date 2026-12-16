// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface ILaunchFactoryGraduation {
    function graduate(address token) external;
    function reportAutoGraduationFailed(address token, uint256 gasRemaining) external;
}

interface ILaunchFactory {
    function graduationThreshold() external view returns (uint256);
}
