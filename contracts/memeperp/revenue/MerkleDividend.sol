// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {RevenueBase} from "./RevenueBase.sol";
import {ProjectRegistry} from "./ProjectRegistry.sol";

/// @notice Holder dividend for tokens without transfer hooks (imported Pancake tokens).
/// The backend replays the token's Transfer log with the platform coin-days rules (7-day 1.2x compounding cap;
/// pools, contracts, the dead address and listed exchange wallets excluded), and the publisher posts one Merkle
/// root per (project, asset, epoch). A root waits `challengePeriod` before it can be claimed; until then the
/// registry's distribution reviewer (or the owner) can veto it and the amount goes back to the inventory.
/// Leaves: keccak256(bytes.concat(keccak256(abi.encode(project, asset, epoch, account, amount)))).
contract MerkleDividend is RevenueBase, Ownable2Step {
    uint256 public constant MAX_REWARD_ASSETS = 8;
    // Default challenge period gives the reviewer and risk service at least a day to recompute a root before payout.
    // Hours-level floor so test deployments can run short challenge/claim windows; production deploys keep the
    // defaults below (1 day / 180 days) or set larger values.
    uint64 public constant MIN_CHALLENGE_PERIOD = 1 hours;
    uint64 public constant MAX_CHALLENGE_PERIOD = 7 days;
    uint64 public constant MIN_CLAIM_WINDOW = 1 hours;

    struct Epoch {
        bytes32 root;
        uint256 total;
        uint256 claimed;
        uint64 claimableAt;
        uint64 expiresAt;
        bool vetoed;
        bool reclaimed;
        bytes32 dataHash; // hash of the published snapshot file, so anyone can recompute the tree
    }

    address public publisher;
    uint64 public challengePeriod = 1 days;
    uint64 public claimWindow = 180 days;

    // project => asset => version => collected budget (informational, per policy version)
    mapping(address => mapping(address => mapping(uint64 => uint256))) public budget;
    // project => asset => tokens collected but not yet assigned to an epoch
    mapping(address => mapping(address => uint256)) public inventory;
    // project => asset => last epoch id (epochs are 1-based)
    mapping(address => mapping(address => uint64)) public epochCount;
    mapping(address => mapping(address => mapping(uint64 => Epoch))) public epochs;
    mapping(bytes32 => mapping(uint256 => uint256)) private _claimedBitmap;
    mapping(address => mapping(address => mapping(address => uint256))) public totalClaimed;

    event PublisherSet(address indexed publisher);
    event RewardFunded(address indexed project, address indexed asset, address indexed from, uint256 amount);
    event WindowsSet(uint64 challengePeriod, uint64 claimWindow);
    event BudgetReceived(address indexed project, address indexed asset, uint64 version, uint256 amount);
    event RootProposed(
        address indexed project,
        address indexed asset,
        uint64 indexed epoch,
        bytes32 root,
        uint256 total,
        uint64 claimableAt,
        bytes32 dataHash
    );
    event RootVetoed(address indexed project, address indexed asset, uint64 indexed epoch, address by);
    event EpochReclaimed(address indexed project, address indexed asset, uint64 indexed epoch, uint256 amount);
    event DividendClaimed(
        address indexed project, address indexed asset, address indexed account, uint64 throughSnapshot, uint256 amount
    );

    constructor(ProjectRegistry r, address governance, address publisher_)
        RevenueBase(r, "MemePerp MerkleDividend")
        Ownable()
    {
        if (governance == address(0) || publisher_ == address(0)) revert Invalid();
        publisher = publisher_;
        _transferOwnership(governance);
    }

    function renounceOwnership() public override onlyOwner {
        revert Invalid();
    }

    function setPublisher(address publisher_) external onlyOwner {
        if (publisher_ == address(0)) revert Invalid();
        publisher = publisher_;
        emit PublisherSet(publisher_);
    }

    function setWindows(uint64 challenge, uint64 window) external onlyOwner {
        if (challenge < MIN_CHALLENGE_PERIOD || challenge > MAX_CHALLENGE_PERIOD || window < MIN_CLAIM_WINDOW) {
            revert Invalid();
        }
        challengePeriod = challenge;
        claimWindow = window;
        emit WindowsSet(challenge, window);
    }

    /// @dev One dividend per project, like CoinDaysDividend; no token observer needed.
    function requiresTokenDividend() external pure returns (bool) {
        return true;
    }

    function dividendRulesVersion() external pure returns (uint256) {
        return 2;
    }

    // Budget only moves to holders through vetoable roots; no swap pricing guard is involved.
    function _requiresExecutionGuard() internal pure override returns (bool) {
        return false;
    }

    /// @dev config: empty, or abi.encode(address[] rewardAssets) (each allowed, at most 8, no duplicates).
    function validateConfig(address, address, bytes calldata config) external view {
        if (config.length == 0) return;
        address[] memory assets = abi.decode(config, (address[]));
        if (assets.length == 0 || assets.length > MAX_REWARD_ASSETS) revert Invalid();
        for (uint256 i; i < assets.length; ++i) {
            if (!registry.allowedAssets(assets[i])) revert Invalid();
            for (uint256 j; j < i; ++j) {
                if (assets[j] == assets[i]) revert Invalid();
            }
        }
    }

    /// @notice Permissionless: pulls the project's allocated budget from the FeePool into the inventory.
    function collectBudget(address project, address asset, uint64 version)
        external
        nonReentrant
        returns (uint256 amount)
    {
        amount = _collectBudget(project, asset, version);
        budget[project][asset][version] += amount;
        inventory[project][asset] += amount;
        emit BudgetReceived(project, asset, version, amount);
    }

    /// @notice Funds the dividend share of a meme coin-margined market's fees, denominated in the meme token itself
    /// (CoinFeeRouter); goes into the inventory the next roots are published from.
    function fundReward(address project, address asset, uint256 amount) external {
        if (asset != project || registry.dividendOf(project) != address(this)) revert Invalid();
        _receiveExact(asset, amount);
        inventory[project][asset] += amount;
        emit RewardFunded(project, asset, msg.sender, amount);
    }

    /// @notice Publishes the next epoch's root. `total` must equal the sum of the tree's leaves.
    function proposeRoot(address project, address asset, bytes32 root, uint256 total, bytes32 dataHash)
        external
        returns (uint64 epoch)
    {
        if (msg.sender != publisher) revert Unauthorized();
        if (registry.dividendOf(project) != address(this) || registry.executionPaused(project)) revert Invalid();
        if (root == 0 || total == 0 || dataHash == 0) revert Invalid();
        if (total > inventory[project][asset]) revert Insufficient();
        inventory[project][asset] -= total;
        epoch = ++epochCount[project][asset];
        uint64 claimableAt = uint64(block.timestamp) + challengePeriod;
        epochs[project][asset][epoch] =
            Epoch(root, total, 0, claimableAt, claimableAt + claimWindow, false, false, dataHash);
        emit RootProposed(project, asset, epoch, root, total, claimableAt, dataHash);
    }

    /// @notice Reviewer or owner rejects a root during its challenge period; the amount returns to the inventory.
    function vetoRoot(address project, address asset, uint64 epoch) external {
        if (msg.sender != registry.distributionReviewer() && msg.sender != owner()) revert Unauthorized();
        Epoch storage e = epochs[project][asset][epoch];
        if (e.root == 0 || e.vetoed || block.timestamp >= e.claimableAt) revert Invalid();
        e.vetoed = true;
        inventory[project][asset] += e.total;
        emit RootVetoed(project, asset, epoch, msg.sender);
    }

    /// @notice Permissionless: returns what an expired epoch left unclaimed to the inventory for the next epoch.
    function reclaimExpired(address project, address asset, uint64 epoch) external returns (uint256 amount) {
        Epoch storage e = epochs[project][asset][epoch];
        if (e.root == 0 || e.vetoed || e.reclaimed || block.timestamp < e.expiresAt) revert Invalid();
        e.reclaimed = true;
        amount = e.total - e.claimed;
        inventory[project][asset] += amount;
        emit EpochReclaimed(project, asset, epoch, amount);
    }

    function isClaimed(address project, address asset, uint64 epoch, address account) public view returns (bool) {
        uint256 index = uint256(uint160(account));
        bytes32 key = keccak256(abi.encode(project, asset, epoch));
        return _claimedBitmap[key][index >> 8] & (1 << (index & 0xff)) != 0;
    }

    function leaf(address project, address asset, uint64 epoch, address account, uint256 amount)
        public
        pure
        returns (bytes32)
    {
        return keccak256(bytes.concat(keccak256(abi.encode(project, asset, epoch, account, amount))));
    }

    /// @notice Anyone may submit; tokens always go to `account`.
    function claim(
        address project,
        address asset,
        uint64 epoch,
        address account,
        uint256 amount,
        bytes32[] calldata proof
    ) external nonReentrant returns (uint256) {
        return _claimLeaf(project, asset, epoch, account, amount, proof, false);
    }

    /// @notice Claims the caller's Merkle holder dividends (USDC only) directly into their SequencerVault in a single transaction.
    function claimToVault(
        address project,
        address asset,
        uint64 epoch,
        uint256 amount,
        bytes32[] calldata proof
    ) external nonReentrant returns (uint256) {
        return _claimLeaf(project, asset, epoch, _revenueSender(), amount, proof, true);
    }

    function _claimLeaf(
        address project,
        address asset,
        uint64 epoch,
        address account,
        uint256 amount,
        bytes32[] calldata proof,
        bool toVault
    ) private returns (uint256) {
        Epoch storage e = epochs[project][asset][epoch];
        if (
            e.root == 0 || e.vetoed || e.reclaimed || block.timestamp < e.claimableAt || block.timestamp >= e.expiresAt
                || amount == 0 || account == address(0)
        ) revert Invalid();
        if (isClaimed(project, asset, epoch, account)) revert Invalid();
        if (!MerkleProof.verifyCalldata(proof, e.root, leaf(project, asset, epoch, account, amount))) revert Invalid();
        if (e.claimed + amount > e.total) revert Insufficient();
        uint256 index = uint256(uint160(account));
        _claimedBitmap[keccak256(abi.encode(project, asset, epoch))][index >> 8] |= 1 << (index & 0xff);
        e.claimed += amount;
        totalClaimed[project][asset][account] += amount;
        if (toVault) _sendToVault(asset, account, amount);
        else _send(asset, account, amount);
        emit DividendClaimed(project, asset, account, epoch, amount);
        return amount;
    }
}
