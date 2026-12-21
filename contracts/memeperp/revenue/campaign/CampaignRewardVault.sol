// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/// @notice On-chain reward custody vault for Ours campaigns (manual fee sweep & transparent balance display).
/// Supports standard ERC-20 / native transfers straight into the contract (e.g. from Safe Multisig after manual fee
/// collection), structured deposit tagging (creation fees vs trading fees), multiple concurrent or sequential campaigns,
/// optional Merkle self-claiming, and full owner (Safe Multisig) withdrawal / upgrade migration.
contract CampaignRewardVault is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error Invalid();
    error CampaignNotFound();
    error AlreadyClaimed();
    error InvalidProof();
    error ExceedsEpochCap();
    error InsufficientBalance();
    error InsufficientUnallocatedBalance();
    error TransferMismatch();
    error UnauthorizedDepositor();

    struct CampaignConfig {
        bool exists;
        bool active;
        uint64 startAt;
        uint64 endAt;
    }

    struct CampaignAccounting {
        uint256 totalFunded;
        uint256 creationFeeFunded;
        uint256 tradingFeeFunded;
        uint256 totalClaimed;
    }

    struct MerkleEpoch {
        bytes32 root;
        uint256 maxClaimable;
        uint256 claimed;
        bytes32 reportHash;
        uint64 publishedAt;
        bool active;
    }

    uint256 public constant MAX_CAMPAIGNS = 32;

    bytes32[] private _campaignIds;
    mapping(bytes32 => CampaignConfig) public campaigns;
    // campaignId => asset => optional tagged accounting
    mapping(bytes32 => mapping(address => CampaignAccounting)) public accounting;
    // asset => total unclaimed tokens currently locked by active Merkle epochs across all coexisting campaigns
    mapping(address => uint256) public reservedUnclaimed;
    // optional operator addresses allowed to call depositManualSweep alongside Safe owner
    mapping(address => bool) public authorizedDepositors;

    // campaignId => asset => epoch => MerkleEpoch (1-based epochs)
    mapping(bytes32 => mapping(address => uint64)) public epochCount;
    mapping(bytes32 => mapping(address => mapping(uint64 => MerkleEpoch))) public epochs;
    // keccak256(campaignId, asset, epoch) => wordIndex => bitmap
    mapping(bytes32 => mapping(uint256 => uint256)) private _claimedBitmap;

    event CampaignUpserted(bytes32 indexed campaignId, uint64 startAt, uint64 endAt, bool active);
    event ManualRewardDeposited(
        bytes32 indexed campaignId,
        address indexed depositor,
        address indexed asset,
        uint256 creationFeeAmount,
        uint256 tradingFeeAmount
    );
    event DirectTransferRecorded(
        bytes32 indexed campaignId,
        address indexed asset,
        uint256 creationFeeAmount,
        uint256 tradingFeeAmount
    );
    event MerkleRootPublished(
        bytes32 indexed campaignId,
        address indexed asset,
        uint64 indexed epoch,
        bytes32 root,
        uint256 maxClaimable,
        bytes32 reportHash
    );
    event MerkleEpochToggled(bytes32 indexed campaignId, address indexed asset, uint64 indexed epoch, bool active);
    event RewardClaimed(
        bytes32 indexed campaignId,
        address indexed asset,
        uint64 indexed epoch,
        uint256 index,
        address account,
        bytes32 roleTag,
        uint256 amount
    );
    event FundsWithdrawn(address indexed asset, address indexed to, uint256 amount);
    event DepositorUpdated(address indexed depositor, bool allowed);

    constructor(address governance) Ownable() {
        if (governance == address(0)) revert Invalid();
        _transferOwnership(governance);
    }

    receive() external payable {}

    function renounceOwnership() public view override onlyOwner {
        revert Invalid();
    }

    /// @notice Registers a new campaign or updates an existing campaign's schedule / active status.
    function upsertCampaign(bytes32 campaignId, uint64 startAt, uint64 endAt, bool active) external onlyOwner {
        if (campaignId == bytes32(0) || endAt <= startAt) revert Invalid();
        CampaignConfig storage cfg = campaigns[campaignId];
        if (!cfg.exists) {
            if (_campaignIds.length >= MAX_CAMPAIGNS) revert Invalid();
            cfg.exists = true;
            _campaignIds.push(campaignId);
        }
        cfg.startAt = startAt;
        cfg.endAt = endAt;
        cfg.active = active;
        emit CampaignUpserted(campaignId, startAt, endAt, active);
    }

    function campaignCount() external view returns (uint256) {
        return _campaignIds.length;
    }

    function campaignIds() external view returns (bytes32[] memory) {
        return _campaignIds;
    }

    /// @notice Real-time actual token/BNB balance sitting inside this reward contract (includes plain ERC-20 transfers).
    function liveBalance(address asset) public view returns (uint256) {
        return asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
    }

    /// @notice Available balance not locked by active unclaimed Merkle epochs across coexisting campaigns.
    function unallocatedBalance(address asset) public view returns (uint256) {
        uint256 bal = liveBalance(asset);
        uint256 locked = reservedUnclaimed[asset];
        return bal > locked ? bal - locked : 0;
    }

    function setAuthorizedDepositor(address depositor, bool allowed) external onlyOwner {
        if (depositor == address(0)) revert Invalid();
        authorizedDepositors[depositor] = allowed;
        emit DepositorUpdated(depositor, allowed);
    }

    /// @notice Manual deposit helper: pulls `creationFeeAmount + tradingFeeAmount` from owner/authorized depositor and tags it to `campaignId`.
    function depositManualSweep(
        bytes32 campaignId,
        address asset,
        uint256 creationFeeAmount,
        uint256 tradingFeeAmount
    ) external payable nonReentrant {
        if (msg.sender != owner() && !authorizedDepositors[msg.sender]) revert UnauthorizedDepositor();
        if (!campaigns[campaignId].exists) revert CampaignNotFound();
        uint256 totalAmount = creationFeeAmount + tradingFeeAmount;
        if (totalAmount == 0) revert Invalid();
        _pullExact(asset, totalAmount);

        CampaignAccounting storage acc = accounting[campaignId][asset];
        acc.creationFeeFunded += creationFeeAmount;
        acc.tradingFeeFunded += tradingFeeAmount;
        acc.totalFunded += totalAmount;
        emit ManualRewardDeposited(campaignId, msg.sender, asset, creationFeeAmount, tradingFeeAmount);
    }

    /// @notice Optional bookkeeping tag when funds were sent via plain ERC-20 `transfer()` from Safe / wallet.
    function recordDirectTransfer(
        bytes32 campaignId,
        address asset,
        uint256 creationFeeAmount,
        uint256 tradingFeeAmount
    ) external onlyOwner {
        if (!campaigns[campaignId].exists) revert CampaignNotFound();
        uint256 addAmount = creationFeeAmount + tradingFeeAmount;
        if (addAmount == 0) revert Invalid();

        CampaignAccounting storage acc = accounting[campaignId][asset];
        acc.creationFeeFunded += creationFeeAmount;
        acc.tradingFeeFunded += tradingFeeAmount;
        acc.totalFunded += addAmount;
        emit DirectTransferRecorded(campaignId, asset, creationFeeAmount, tradingFeeAmount);
    }

    /// @notice Publishes a Merkle root for settled campaign rewards (Creators 25% / Traders 55% / LPs 20%).
    function publishMerkleRoot(
        bytes32 campaignId,
        address asset,
        bytes32 root,
        uint256 maxClaimable,
        bytes32 reportHash
    ) external onlyOwner returns (uint64 epoch) {
        if (!campaigns[campaignId].exists) revert CampaignNotFound();
        if (root == bytes32(0) || maxClaimable == 0) revert Invalid();
        if (maxClaimable > unallocatedBalance(asset)) revert InsufficientUnallocatedBalance();

        reservedUnclaimed[asset] += maxClaimable;
        epoch = epochCount[campaignId][asset] + 1;
        epochCount[campaignId][asset] = epoch;
        epochs[campaignId][asset][epoch] = MerkleEpoch({
            root: root,
            maxClaimable: maxClaimable,
            claimed: 0,
            reportHash: reportHash,
            publishedAt: uint64(block.timestamp),
            active: true
        });
        emit MerkleRootPublished(campaignId, asset, epoch, root, maxClaimable, reportHash);
    }

    function setMerkleEpochActive(bytes32 campaignId, address asset, uint64 epoch, bool active) external onlyOwner {
        if (epoch == 0 || epoch > epochCount[campaignId][asset]) revert Invalid();
        MerkleEpoch storage ep = epochs[campaignId][asset][epoch];
        if (ep.active == active) return;
        uint256 remaining = ep.maxClaimable - ep.claimed;
        if (active) {
            if (remaining > unallocatedBalance(asset)) revert InsufficientUnallocatedBalance();
            reservedUnclaimed[asset] += remaining;
        } else {
            reservedUnclaimed[asset] -= remaining;
        }
        ep.active = active;
        emit MerkleEpochToggled(campaignId, asset, epoch, active);
    }

    function isClaimed(bytes32 campaignId, address asset, uint64 epoch, uint256 index) public view returns (bool) {
        bytes32 bucket = keccak256(abi.encode(campaignId, asset, epoch));
        uint256 word = _claimedBitmap[bucket][index / 256];
        uint256 mask = (1 << (index % 256));
        return word & mask == mask;
    }

    function claim(
        bytes32 campaignId,
        address asset,
        uint64 epoch,
        uint256 index,
        address account,
        bytes32 roleTag,
        uint256 amount,
        bytes32[] calldata proof
    ) external nonReentrant {
        if (account == address(0) || amount == 0) revert Invalid();
        MerkleEpoch storage ep = epochs[campaignId][asset][epoch];
        if (!ep.active || ep.root == bytes32(0)) revert Invalid();
        if (isClaimed(campaignId, asset, epoch, index)) revert AlreadyClaimed();
        if (ep.claimed + amount > ep.maxClaimable) revert ExceedsEpochCap();

        bytes32 leaf = keccak256(
            bytes.concat(keccak256(abi.encode(campaignId, asset, epoch, index, account, roleTag, amount)))
        );
        if (!MerkleProof.verify(proof, ep.root, leaf)) revert InvalidProof();

        bytes32 bucket = keccak256(abi.encode(campaignId, asset, epoch));
        _claimedBitmap[bucket][index / 256] |= (1 << (index % 256));

        ep.claimed += amount;
        reservedUnclaimed[asset] -= amount;
        accounting[campaignId][asset].totalClaimed += amount;
        _sendExact(asset, account, amount);
        emit RewardClaimed(campaignId, asset, epoch, index, account, roleTag, amount);
    }

    /// @notice Owner (Safe Multisig) withdrawal of unallocated funds (pause active Merkle epochs first if migrating reserved funds).
    function withdraw(address asset, address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0) || to == address(this) || amount == 0) revert Invalid();
        if (amount > unallocatedBalance(asset)) revert InsufficientUnallocatedBalance();
        _sendExact(asset, to, amount);
        emit FundsWithdrawn(asset, to, amount);
    }

    function _pullExact(address asset, uint256 amount) private {
        if (asset == address(0)) {
            if (msg.value != amount) revert TransferMismatch();
        } else {
            if (msg.value != 0) revert Invalid();
            uint256 before_ = IERC20(asset).balanceOf(address(this));
            IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
            if (IERC20(asset).balanceOf(address(this)) != before_ + amount) revert TransferMismatch();
        }
    }

    function _sendExact(address asset, address to, uint256 amount) private {
        uint256 before_ = liveBalance(asset);
        if (asset == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferMismatch();
        } else {
            uint256 dstBefore = IERC20(asset).balanceOf(to);
            IERC20(asset).safeTransfer(to, amount);
            if (IERC20(asset).balanceOf(to) != dstBefore + amount) revert TransferMismatch();
        }
        if (liveBalance(asset) + amount != before_) revert TransferMismatch();
    }
}
