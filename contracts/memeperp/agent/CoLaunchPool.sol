// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IMarketRegistry, MarketModules} from "../interfaces/IMarketRegistry.sol";

interface IMemePerpFactory {
    struct CreateParams {
        bytes32 asset;
        uint256 maxLeverage;
        uint256 lpUsdc;
        bytes moduleParams;
    }

    function createMarket(CreateParams calldata params) external payable returns (address gmxMarket);
    function pendingSeedMarket(address token) external view returns (address gmxMarket);
    function completeProject(address token, uint256 maxMarkets) external;
    function projectGlv(address token) external view returns (address glv);
}

interface IMarketRegistryExtras {
    function sequencerVault() external view returns (address);
    function projectGlv(address token) external view returns (address);
}

interface ICoLaunchSequencerVault {
    function setAutoDeposit(bool enabled) external;
}

interface IPerpFeeRouter {
    function claimDev(address to) external returns (uint256 amount);
    function projectRegistry() external view returns (address);
}

interface IProjectRegistryStrategies {
    function strategiesOf(address project) external view returns (address[] memory);
}

interface ICreatorIncomeModule {
    function claimIncome(address asset) external returns (uint256 amount);
}

/// @notice EIP-1167 cloneable Co-Launch Pool for AI Agent & community crowdfunded MemePerp market launches.
/// Enforces cryptographic CreateParams hash commitment, dev == address(this) custody of initial LP/Meme tokens,
/// ongoing creator USDC fee split between proposer and contributors, and 100% lossless refund on expiry/cancellation.
contract CoLaunchPool is ReentrancyGuard {
    using SafeERC20 for IERC20;

    error AlreadyInitialized();
    error Unauthorized();
    error InvalidParams();
    error InvalidState();
    error ZeroAmount();
    error DeadlineExpired();
    error DeadlineNotReached();
    error TargetAlreadyReached();
    error TargetNotReached();
    error LaunchParamsHashMismatch();
    error InvalidLaunchDevOrQuote();
    error InvalidLaunchMarket();
    error NothingToClaim();
    error AllocationAlreadyClaimed();
    error NothingToRefund();

    uint256 public constant BPS = 10_000;

    enum Status {
        Funding,
        Launched,
        Cancelled
    }

    struct StrategyAllocation {
        bytes32 strategyId;
        uint16 weightBps;
        uint16 perpWeightBps;
        bytes config;
    }

    struct Policy {
        uint16 platformBps;
        StrategyAllocation[] strategies;
    }

    struct MemeParams {
        string name;
        string symbol;
        string tokenURI;
        address dev;
        address quote;
        uint256 supply;
        uint256 phantomQuote;
        uint256 curveFeeBps;
        uint256 graduationThreshold;
        bytes32 tokenSalt;
        uint16 buyTaxBps;
        uint16 sellTaxBps;
        uint16 transferTaxBps;
        Policy policy;
        uint256 devBuyQuote;
        uint256 minDevTokens;
        uint16 miningBps;
        address miningReserve;
        uint8 fundingTier;
    }

    struct InitParams {
        address factory;
        address proposer;
        address usdc;
        uint8 usdcDecimals;
        address memePerpFactory;
        address marketRegistry;
        string title;
        string agentSlug;
        bytes32 asset;
        uint256 targetUsdc;
        uint256 initialSeedUsdc;
        uint64 deadline;
        uint16 proposerDevShareBps;
        bytes32 launchParamsHash;
    }

    bool private _initialized;

    Status public status;
    address public factory;
    address public proposer;
    address public usdc;
    uint8 public usdcDecimals;
    address public memePerpFactory;
    address public marketRegistry;

    string public title;
    string public agentSlug;
    bytes32 public asset;
    uint256 public targetUsdc;
    uint256 public totalContributed;
    uint64 public deadline;
    uint16 public proposerDevShareBps;
    bytes32 public launchParamsHash;

    address public gmxMarket;
    address public launchedToken;
    address public distributor;
    address public lpToken;
    uint256 public initialLpShares;
    uint256 public initialMemeTokens;

    uint256 public contributorCount;
    mapping(address => uint256) public contributions;
    mapping(address => bool) public allocationClaimed;

    // Ongoing creator dev USDC revenue accounting
    uint256 public proposerClaimableUsdc;
    uint256 public accDevUsdcPerContributionE18;
    uint256 public unclaimedUsdcReserve;
    mapping(address => uint256) public contributorRewardDebt;

    event Contributed(address indexed contributor, uint256 usdcAmount, uint256 totalContributed);
    event LaunchFinalized(
        address indexed gmxMarket,
        address indexed launchedToken,
        address indexed lpToken,
        uint256 initialLpShares,
        uint256 initialMemeTokens
    );
    event LaunchAllocationClaimed(address indexed contributor, uint256 lpOut, uint256 memeOut);
    event CreatorRevenueHarvested(uint256 newlyHarvested, uint256 proposerShare, uint256 contributorShare);
    event CreatorRevenueClaimed(address indexed account, uint256 usdcOut);
    event ProposalCancelled(address indexed triggeredBy);
    event Refunded(address indexed contributor, uint256 usdcRefunded);

    constructor() {
        _initialized = true;
    }

    function initialize(InitParams calldata p) external {
        if (_initialized) revert AlreadyInitialized();
        if (
            p.factory == address(0) ||
            p.proposer == address(0) ||
            p.usdc == address(0) ||
            p.memePerpFactory == address(0) ||
            p.marketRegistry == address(0) ||
            p.initialSeedUsdc == 0 ||
            p.targetUsdc < p.initialSeedUsdc ||
            p.launchParamsHash == bytes32(0)
        ) {
            revert InvalidParams();
        }
        if (IERC20(p.usdc).balanceOf(address(this)) < p.initialSeedUsdc) revert InvalidParams();

        _initialized = true;
        status = Status.Funding;

        factory = p.factory;
        proposer = p.proposer;
        usdc = p.usdc;
        usdcDecimals = p.usdcDecimals;
        memePerpFactory = p.memePerpFactory;
        marketRegistry = p.marketRegistry;

        title = p.title;
        agentSlug = p.agentSlug;
        asset = p.asset;
        targetUsdc = p.targetUsdc;
        deadline = p.deadline;
        proposerDevShareBps = p.proposerDevShareBps;
        launchParamsHash = p.launchParamsHash;

        contributions[p.proposer] = p.initialSeedUsdc;
        totalContributed = p.initialSeedUsdc;
        contributorCount = 1;

        _disableSequencerAutoDeposit();

        emit Contributed(p.proposer, p.initialSeedUsdc, p.initialSeedUsdc);
    }

    // -------------------------------------------------------------------------
    // Crowdfunding & Market Launch Finalization
    // -------------------------------------------------------------------------

    function contribute(uint256 usdcAmount) external nonReentrant {
        if (status != Status.Funding) revert InvalidState();
        if (block.timestamp >= deadline) revert DeadlineExpired();
        if (totalContributed >= targetUsdc) revert TargetAlreadyReached();
        if (usdcAmount == 0) revert ZeroAmount();

        uint256 remaining = targetUsdc - totalContributed;
        uint256 actual = usdcAmount < remaining ? usdcAmount : remaining;

        uint256 balBefore = IERC20(usdc).balanceOf(address(this));
        IERC20(usdc).safeTransferFrom(msg.sender, address(this), actual);
        uint256 received = IERC20(usdc).balanceOf(address(this)) - balBefore;
        if (received == 0 || received > remaining) revert InvalidParams();

        if (contributions[msg.sender] == 0) {
            unchecked {
                ++contributorCount;
            }
        }
        contributions[msg.sender] += received;
        totalContributed += received;

        emit Contributed(msg.sender, received, totalContributed);
    }

    function finalizeLaunch(IMemePerpFactory.CreateParams calldata params)
        external
        nonReentrant
        returns (address launchedMarket)
    {
        if (status != Status.Funding) revert InvalidState();
        if (totalContributed != targetUsdc) revert TargetNotReached();
        if (keccak256(abi.encode(params)) != launchParamsHash) revert LaunchParamsHashMismatch();
        if (params.asset != asset) revert InvalidParams();

        MemeParams memory mp = abi.decode(params.moduleParams, (MemeParams));
        if (mp.dev != address(this) || mp.quote != usdc) revert InvalidLaunchDevOrQuote();

        _disableSequencerAutoDeposit();

        IERC20(usdc).forceApprove(memePerpFactory, targetUsdc);
        launchedMarket = IMemePerpFactory(memePerpFactory).createMarket(params);
        IERC20(usdc).forceApprove(memePerpFactory, 0);

        if (launchedMarket == address(0)) revert InvalidLaunchMarket();
        gmxMarket = launchedMarket;

        MarketModules memory mods = IMarketRegistry(marketRegistry).modules(launchedMarket);
        launchedToken = mods.token;
        distributor = mods.distributor;

        // If shared GLV deferred wrapping is pending, complete it immediately so GLV shares land here
        if (launchedToken != address(0)) {
            address pendingMarket;
            try IMemePerpFactory(memePerpFactory).pendingSeedMarket(launchedToken) returns (address pm) {
                pendingMarket = pm;
            } catch {}
            if (pendingMarket != address(0)) {
                IMemePerpFactory(memePerpFactory).completeProject(launchedToken, 0);
            }
        }

        // Detect which LP token this pool holds (GLV token if present & non-zero balance, else GM market token)
        address glvToken = _resolveProjectGlv(launchedToken);
        if (glvToken != address(0) && IERC20(glvToken).balanceOf(address(this)) > 0) {
            lpToken = glvToken;
        } else {
            lpToken = launchedMarket;
        }

        initialLpShares = IERC20(lpToken).balanceOf(address(this));
        initialMemeTokens = launchedToken != address(0) ? IERC20(launchedToken).balanceOf(address(this)) : 0;

        // Any unspent USDC left over after createMarket (e.g. bonding curve cap dust refund) belongs 100% pro-rata
        // to contributors (0% proposer cut) so raise principal can never be siphoned as creator fees.
        uint256 leftoverUsdc = IERC20(usdc).balanceOf(address(this));
        if (leftoverUsdc > 0) {
            uint256 deltaAcc = Math.mulDiv(leftoverUsdc, 1e18, targetUsdc);
            if (deltaAcc > 0) {
                accDevUsdcPerContributionE18 = deltaAcc;
                unclaimedUsdcReserve = Math.mulDiv(deltaAcc, targetUsdc, 1e18);
            }
        }

        status = Status.Launched;

        emit LaunchFinalized(launchedMarket, launchedToken, lpToken, initialLpShares, initialMemeTokens);
    }

    function claimLaunchAllocation() external nonReentrant returns (uint256 lpOut, uint256 memeOut) {
        if (status != Status.Launched) revert InvalidState();
        uint256 userContrib = contributions[msg.sender];
        if (userContrib == 0) revert NothingToClaim();
        if (allocationClaimed[msg.sender]) revert AllocationAlreadyClaimed();

        allocationClaimed[msg.sender] = true;

        if (initialLpShares > 0 && lpToken != address(0)) {
            lpOut = Math.mulDiv(userContrib, initialLpShares, targetUsdc);
            if (lpOut > 0) {
                IERC20(lpToken).safeTransfer(msg.sender, lpOut);
            }
        }
        if (initialMemeTokens > 0 && launchedToken != address(0)) {
            memeOut = Math.mulDiv(userContrib, initialMemeTokens, targetUsdc);
            if (memeOut > 0) {
                IERC20(launchedToken).safeTransfer(msg.sender, memeOut);
            }
        }

        emit LaunchAllocationClaimed(msg.sender, lpOut, memeOut);
    }

    // -------------------------------------------------------------------------
    // Ongoing Creator `dev` USDC Revenue Split
    // -------------------------------------------------------------------------

    function harvestCreatorRevenue() public nonReentrant returns (uint256 newlyHarvested) {
        return _harvestCreatorRevenue();
    }

    function claimCreatorRevenue() external nonReentrant returns (uint256 usdcOut) {
        if (status != Status.Launched) revert InvalidState();

        _harvestCreatorRevenue();

        uint256 propAmt;
        if (msg.sender == proposer && proposerClaimableUsdc > 0) {
            propAmt = proposerClaimableUsdc;
            proposerClaimableUsdc = 0;
        }

        uint256 contribAmt;
        uint256 userContrib = contributions[msg.sender];
        if (userContrib > 0) {
            uint256 totalEarned = Math.mulDiv(userContrib, accDevUsdcPerContributionE18, 1e18);
            uint256 debt = contributorRewardDebt[msg.sender];
            if (totalEarned > debt) {
                contribAmt = totalEarned - debt;
                contributorRewardDebt[msg.sender] = totalEarned;
            }
        }

        usdcOut = propAmt + contribAmt;
        if (usdcOut > 0) {
            unclaimedUsdcReserve = unclaimedUsdcReserve >= usdcOut ? unclaimedUsdcReserve - usdcOut : 0;
            IERC20(usdc).safeTransfer(msg.sender, usdcOut);
            emit CreatorRevenueClaimed(msg.sender, usdcOut);
        }
    }

    function pendingCreatorRevenue(address account) external view returns (uint256 pendingUsdc) {
        if (status != Status.Launched) return 0;
        if (account == proposer) {
            pendingUsdc += proposerClaimableUsdc;
        }
        uint256 userContrib = contributions[account];
        if (userContrib > 0) {
            uint256 totalEarned = Math.mulDiv(userContrib, accDevUsdcPerContributionE18, 1e18);
            uint256 debt = contributorRewardDebt[account];
            if (totalEarned > debt) {
                pendingUsdc += totalEarned - debt;
            }
        }
    }

    function _harvestCreatorRevenue() internal returns (uint256 newlyHarvested) {
        if (status != Status.Launched) revert InvalidState();

        if (distributor != address(0)) {
            try IPerpFeeRouter(distributor).claimDev(address(this)) {} catch {}

            // Also support v2 project CreatorStrategy income modules if configured to address(this)
            if (launchedToken != address(0)) {
                address projReg;
                try IPerpFeeRouter(distributor).projectRegistry() returns (address pr) {
                    projReg = pr;
                } catch {}
                if (projReg != address(0)) {
                    try IProjectRegistryStrategies(projReg).strategiesOf(launchedToken) returns (
                        address[] memory strats
                    ) {
                        for (uint256 i; i < strats.length; ++i) {
                            try ICreatorIncomeModule(strats[i]).claimIncome(usdc) {} catch {}
                        }
                    } catch {}
                }
            }
        }

        uint256 currentBalance = IERC20(usdc).balanceOf(address(this));
        if (currentBalance <= unclaimedUsdcReserve) return 0;

        newlyHarvested = currentBalance - unclaimedUsdcReserve;
        uint256 proposerShare = Math.mulDiv(newlyHarvested, proposerDevShareBps, BPS);
        uint256 contributorShare = newlyHarvested - proposerShare;

        proposerClaimableUsdc += proposerShare;

        uint256 allocatedContributorUsdc;
        if (contributorShare > 0) {
            uint256 deltaAcc = Math.mulDiv(contributorShare, 1e18, targetUsdc);
            if (deltaAcc > 0) {
                accDevUsdcPerContributionE18 += deltaAcc;
                allocatedContributorUsdc = Math.mulDiv(deltaAcc, targetUsdc, 1e18);
            }
        }

        unclaimedUsdcReserve += proposerShare + allocatedContributorUsdc;

        emit CreatorRevenueHarvested(newlyHarvested, proposerShare, allocatedContributorUsdc);
    }

    // -------------------------------------------------------------------------
    // 100% Lossless Refund if Unfilled / Expired
    // -------------------------------------------------------------------------

    function cancelByProposer() external {
        if (msg.sender != proposer) revert Unauthorized();
        if (status != Status.Funding) revert InvalidState();
        if (totalContributed >= targetUsdc) revert TargetAlreadyReached();

        status = Status.Cancelled;
        emit ProposalCancelled(msg.sender);
    }

    function refund() external nonReentrant returns (uint256 usdcRefunded) {
        if (status == Status.Funding) {
            if (block.timestamp < deadline) revert DeadlineNotReached();
            if (totalContributed >= targetUsdc) revert TargetAlreadyReached();
            status = Status.Cancelled;
            emit ProposalCancelled(msg.sender);
        } else if (status != Status.Cancelled) {
            revert InvalidState();
        }

        usdcRefunded = contributions[msg.sender];
        if (usdcRefunded == 0) revert NothingToRefund();

        contributions[msg.sender] = 0;
        IERC20(usdc).safeTransfer(msg.sender, usdcRefunded);

        emit Refunded(msg.sender, usdcRefunded);
    }

    // -------------------------------------------------------------------------
    // Internal Helpers & Multicall Summary
    // -------------------------------------------------------------------------

    function _disableSequencerAutoDeposit() internal {
        if (marketRegistry == address(0)) return;
        address sv;
        try IMarketRegistryExtras(marketRegistry).sequencerVault() returns (address v) {
            sv = v;
        } catch {}
        if (sv != address(0)) {
            try ICoLaunchSequencerVault(sv).setAutoDeposit(false) {} catch {}
        }
    }

    function _resolveProjectGlv(address token) internal view returns (address glvToken) {
        if (token == address(0)) return address(0);
        try IMemePerpFactory(memePerpFactory).projectGlv(token) returns (address g1) {
            glvToken = g1;
        } catch {}
        if (glvToken == address(0)) {
            try IMarketRegistryExtras(marketRegistry).projectGlv(token) returns (address g2) {
                glvToken = g2;
            } catch {}
        }
    }

    function getProposalSummary()
        external
        view
        returns (
            uint8 status_,
            address proposer_,
            string memory title_,
            string memory agentSlug_,
            bytes32 asset_,
            uint256 targetUsdc_,
            uint256 totalContributed_,
            uint64 deadline_,
            uint16 proposerDevShareBps_,
            bytes32 launchParamsHash_,
            address gmxMarket_,
            address launchedToken_,
            address lpToken_,
            uint256 initialLpShares_
        )
    {
        status_ = uint8(status);
        proposer_ = proposer;
        title_ = title;
        agentSlug_ = agentSlug;
        asset_ = asset;
        targetUsdc_ = targetUsdc;
        totalContributed_ = totalContributed;
        deadline_ = deadline;
        proposerDevShareBps_ = proposerDevShareBps;
        launchParamsHash_ = launchParamsHash;
        gmxMarket_ = gmxMarket;
        launchedToken_ = launchedToken;
        lpToken_ = lpToken;
        initialLpShares_ = initialLpShares;
    }
}
