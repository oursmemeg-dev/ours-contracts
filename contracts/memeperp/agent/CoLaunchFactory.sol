// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {CoLaunchPool, IMemePerpFactory} from "./CoLaunchPool.sol";

/// @notice Factory for deploying EIP-1167 CoLaunchPool clones with dynamic USDC decimals (6 or 18),
/// mandatory $50 proposer seed commitment, and deterministic pool address prediction.
contract CoLaunchFactory is ReentrancyGuard {
    using SafeERC20 for IERC20;

    error InvalidAddress();
    error InvalidDecimals();
    error InvalidTitle();
    error InvalidAsset();
    error InvalidLaunchHash();
    error SeedBelowMinimum(uint256 provided, uint256 minimum);
    error TargetBelowSeed(uint256 target, uint256 seed);
    error InvalidDeadline(uint64 deadline, uint256 minAllowed, uint256 maxAllowed);
    error InvalidProposerDevShare(uint16 bps);

    uint256 public constant MIN_PROPOSER_SEED_USD = 50;
    uint16 public constant MAX_PROPOSER_DEV_SHARE_BPS = 5000; // 50%
    uint256 public constant MIN_DURATION = 10 minutes;
    uint256 public constant MAX_DURATION = 14 days;

    address public immutable usdc;
    uint8 public immutable usdcDecimals;
    uint256 public immutable oneUsdc;
    address public immutable memePerpFactory;
    address public immutable marketRegistry;
    address public immutable poolImplementation;

    address[] public allProposals;
    mapping(address => bool) public isProposal;
    mapping(address => address[]) public proposalsByProposer;

    struct CreateProposalParams {
        string title;
        string agentSlug;
        bytes32 asset; // e.g. bytes32("BTC")
        uint256 targetUsdc; // total USDC to raise (must cover factory creationFee + lpUsdc + any usdc devBuy)
        uint256 initialSeedUsdc; // >= 50 * oneUsdc pulled from msg.sender (proposer)
        uint64 deadline; // block.timestamp + 10m..14d
        uint16 proposerDevShareBps; // 0..5000: proposer's cut of future dev creator USDC fees; remainder goes pro-rata to contributors
        bytes32 launchParamsHash; // keccak256(abi.encode(CreateParams)) commitment so params cannot be bait-and-switched!
    }

    event CoLaunchCreated(
        address indexed pool,
        address indexed proposer,
        string title,
        string agentSlug,
        bytes32 indexed asset,
        uint256 targetUsdc,
        uint256 initialSeedUsdc,
        uint64 deadline,
        uint16 proposerDevShareBps,
        bytes32 launchParamsHash
    );

    constructor(address usdc_, address memePerpFactory_, address marketRegistry_) {
        if (usdc_ == address(0) || memePerpFactory_ == address(0) || marketRegistry_ == address(0)) {
            revert InvalidAddress();
        }
        uint8 dec = IERC20Metadata(usdc_).decimals();
        if (dec > 36) revert InvalidDecimals();

        usdc = usdc_;
        usdcDecimals = dec;
        oneUsdc = 10 ** dec;
        memePerpFactory = memePerpFactory_;
        marketRegistry = marketRegistry_;
        poolImplementation = address(new CoLaunchPool());
    }

    function createProposal(CreateProposalParams calldata p) external nonReentrant returns (address pool) {
        if (bytes(p.title).length == 0) revert InvalidTitle();
        if (p.asset == bytes32(0)) revert InvalidAsset();
        if (p.launchParamsHash == bytes32(0)) revert InvalidLaunchHash();
        if (p.proposerDevShareBps > MAX_PROPOSER_DEV_SHARE_BPS) {
            revert InvalidProposerDevShare(p.proposerDevShareBps);
        }

        uint256 minSeed = MIN_PROPOSER_SEED_USD * oneUsdc;
        if (p.initialSeedUsdc < minSeed) revert SeedBelowMinimum(p.initialSeedUsdc, minSeed);
        if (p.targetUsdc < p.initialSeedUsdc) revert TargetBelowSeed(p.targetUsdc, p.initialSeedUsdc);

        uint256 minDeadline = block.timestamp + MIN_DURATION;
        uint256 maxDeadline = block.timestamp + MAX_DURATION;
        if (p.deadline < minDeadline || p.deadline > maxDeadline) {
            revert InvalidDeadline(p.deadline, minDeadline, maxDeadline);
        }

        pool = Clones.clone(poolImplementation);
        allProposals.push(pool);
        isProposal[pool] = true;
        proposalsByProposer[msg.sender].push(pool);

        IERC20(usdc).safeTransferFrom(msg.sender, pool, p.initialSeedUsdc);
        uint256 funded = IERC20(usdc).balanceOf(pool);
        if (funded < minSeed) revert SeedBelowMinimum(funded, minSeed);

        CoLaunchPool.InitParams memory initP;
        initP.factory = address(this);
        initP.proposer = msg.sender;
        initP.usdc = usdc;
        initP.usdcDecimals = usdcDecimals;
        initP.memePerpFactory = memePerpFactory;
        initP.marketRegistry = marketRegistry;
        initP.title = p.title;
        initP.agentSlug = p.agentSlug;
        initP.asset = p.asset;
        initP.targetUsdc = p.targetUsdc;
        initP.initialSeedUsdc = funded;
        initP.deadline = p.deadline;
        initP.proposerDevShareBps = p.proposerDevShareBps;
        initP.launchParamsHash = p.launchParamsHash;
        CoLaunchPool(pool).initialize(initP);

        emit CoLaunchCreated(
            pool,
            msg.sender,
            p.title,
            p.agentSlug,
            p.asset,
            p.targetUsdc,
            funded,
            p.deadline,
            p.proposerDevShareBps,
            p.launchParamsHash
        );
    }

    function allProposalsCount() external view returns (uint256) {
        return allProposals.length;
    }

    function getProposals(uint256 offset, uint256 limit) external view returns (address[] memory list) {
        uint256 total = allProposals.length;
        if (offset >= total || limit == 0) return new address[](0);
        uint256 end = offset + limit;
        if (end > total) end = total;
        uint256 len = end - offset;
        list = new address[](len);
        for (uint256 i; i < len; ++i) {
            list[i] = allProposals[offset + i];
        }
    }

    function getProposerProposals(address proposer) external view returns (address[] memory) {
        return proposalsByProposer[proposer];
    }

    /// @notice Predicts the address of the next CoLaunchPool clone (so proposer can set MemeParams.dev = pool before hashing).
    /// Note: constructor deployed `poolImplementation` at contract nonce 1, so proposal `i` is deployed at nonce `2 + i`.
    function predictNextPoolAddress() external view returns (address) {
        return _computeCreateAddress(address(this), 2 + allProposals.length);
    }

    function computeLaunchParamsHash(IMemePerpFactory.CreateParams calldata params) external pure returns (bytes32) {
        return keccak256(abi.encode(params));
    }

    function _computeCreateAddress(address deployer, uint256 nonce) internal pure returns (address) {
        bytes memory data;
        if (nonce == 0x00) {
            data = abi.encodePacked(bytes1(0xd6), bytes1(0x94), deployer, bytes1(0x80));
        } else if (nonce <= 0x7f) {
            data = abi.encodePacked(bytes1(0xd6), bytes1(0x94), deployer, uint8(nonce));
        } else if (nonce <= 0xff) {
            data = abi.encodePacked(bytes1(0xd7), bytes1(0x94), deployer, bytes1(0x81), uint8(nonce));
        } else if (nonce <= 0xffff) {
            data = abi.encodePacked(bytes1(0xd8), bytes1(0x94), deployer, bytes1(0x82), uint16(nonce));
        } else if (nonce <= 0xffffff) {
            data = abi.encodePacked(bytes1(0xd9), bytes1(0x94), deployer, bytes1(0x83), uint24(nonce));
        } else {
            data = abi.encodePacked(bytes1(0xda), bytes1(0x94), deployer, bytes1(0x84), uint32(nonce));
        }
        return address(uint160(uint256(keccak256(data))));
    }
}
