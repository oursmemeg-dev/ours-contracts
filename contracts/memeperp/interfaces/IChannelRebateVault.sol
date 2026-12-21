// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

interface IChannelRebateVault {
    function channelKeyOf(string calldata slug) external pure returns (bytes14);
    function packChannelTag(bytes14 trafficKey, bytes14 walletKey) external pure returns (bytes32);
    function unpackChannelTag(bytes32 tag)
        external
        pure
        returns (bool valid, bytes14 trafficKey, bytes14 walletKey);

    function recordPerpFee(
        address trader,
        bytes32 channelTag,
        address asset,
        uint256 fee,
        uint16 maxRoomBps
    ) external returns (uint256 rebate);

    function distributeSource(address asset, uint256 fundedAmount) external returns (uint256 distributed);

    function quoteCurveRebate(
        address project,
        address trader,
        bytes32 channelTag,
        uint256 fee,
        uint16 maxRoomBps
    ) external view returns (uint256 totalRebate);

    function accrueCurveFee(
        address project,
        address trader,
        bytes32 channelTag,
        address asset,
        uint256 fee,
        uint16 maxRoomBps
    ) external payable returns (uint256 accrued);

    function flushSource(address asset) external returns (uint256 distributed);
    function flushSourceFor(address source, address asset) external returns (uint256 distributed);
}

interface IChannelVaultMarketRegistry {
    function channelRebateVault() external view returns (address);
}

interface IChannelVaultProjectRegistry {
    function channelRebateVault() external view returns (address);
}

interface IChannelAwareDistributor {
    function onTradeFee(address trader, address referrer, bytes32 channelTag, uint256 feeUsdc) external;
}
