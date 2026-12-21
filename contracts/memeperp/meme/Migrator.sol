// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {IPancakeV2Factory, IPancakeV2Pair} from "../interfaces/IPancakeV2.sol";
import {ProjectRegistry} from "../revenue/ProjectRegistry.sol";
import {MemeToken} from "./MemeToken.sol";
import {LpLocker} from "./LpLocker.sol";
import {MemeTwapOracle} from "../oracle/MemeTwapOracle.sol";
import {IWNT} from "../interfaces/IWNT.sol";

/// @notice Seeds the official Pancake V2 pair with the curve's final reserves and locks the LP.
/// Only the launch factory may migrate; pair creation and binding happen in the same launch transaction.
contract Migrator is ReentrancyGuard {
    using SafeERC20 for IERC20;

    error Unauthorized();
    error InvalidSeed();
    error AlreadyMigrated();
    error DirtyPair();

    ProjectRegistry public immutable registry;
    IPancakeV2Factory public immutable v2Factory;
    LpLocker public immutable locker;
    address public immutable factory;
    address public immutable wnt;

    mapping(address => address) public pairOf;
    mapping(address => bool) public migrated;

    event Migrated(address indexed project, address indexed pair, uint256 tokenSeed, uint256 quoteSeed, uint256 lp);
    event PreMigrationQuoteDonation(address indexed project, address indexed pair, uint256 quoteReserve);
    event Rescued(address indexed asset, address indexed to, uint256 amount);

    receive() external payable {}

    constructor(ProjectRegistry registry_, IPancakeV2Factory v2Factory_, LpLocker locker_, address factory_, address wnt_) {
        if (
            address(registry_).code.length == 0 || address(v2Factory_).code.length == 0
                || address(locker_).code.length == 0 || factory_ == address(0)
                || wnt_ == address(0) || wnt_.code.length == 0
        ) revert InvalidSeed();
        registry = registry_;
        v2Factory = v2Factory_;
        locker = locker_;
        factory = factory_;
        wnt = wnt_;
    }

    /// @notice Called after CurvePool.graduate(migrator) moved the final reserves here.
    function migrate(address project, uint256 tokenSeed, uint256 quoteSeed)
        external
        nonReentrant
        returns (address pair, uint256 lp)
    {
        if (msg.sender != factory) revert Unauthorized();
        if (migrated[project]) revert AlreadyMigrated();
        address quote = registry.quoteAsset(project);
        bool nativeQuote = quote == address(0);
        address pairQuote = nativeQuote ? wnt : quote;
        if (project.code.length == 0) revert InvalidSeed();

        pair = v2Factory.getPair(project, pairQuote);
        if (pair == address(0)) pair = v2Factory.createPair(project, pairQuote);
        if (IPancakeV2Pair(pair).totalSupply() != 0) revert DirtyPair();
        // Donations can arrive before migration; skim excess to platformRecipient instead of stranding in factory.
        IPancakeV2Pair(pair).skim(registry.platformRecipient());
        // The pair exists from launch on, so anyone can donate the quote token and call sync(): requiring both reserves
        // to be empty would let 1 wei block graduation forever (and lock the curve, which stops trading once sold out).
        // A quote-only reserve is accepted: it joins the locked liquidity and only raises the opening price, at the
        // donor's cost. The meme cannot reach the pair before graduation (MemeToken lets only the migrator send it
        // there), so a meme reserve means the pair was seeded elsewhere and is refused.
        (uint112 r0, uint112 r1,) = IPancakeV2Pair(pair).getReserves();
        bool tokenIs0 = IPancakeV2Pair(pair).token0() == project;
        uint256 memeReserve = tokenIs0 ? r0 : r1;
        if (memeReserve != 0) revert DirtyPair();
        uint256 quoteReserveBefore = tokenIs0 ? r1 : r0;
        if (quoteReserveBefore != 0) emit PreMigrationQuoteDonation(project, pair, quoteReserveBefore);

        if (tokenSeed == 0 || quoteSeed == 0) revert InvalidSeed();
        if (IERC20(project).balanceOf(address(this)) < tokenSeed) revert InvalidSeed();
        if (nativeQuote) {
            if (address(this).balance < quoteSeed) revert InvalidSeed();
            IWNT(wnt).deposit{value: quoteSeed}();
        } else if (IERC20(quote).balanceOf(address(this)) < quoteSeed) {
            revert InvalidSeed();
        }

        IERC20(project).safeTransfer(pair, tokenSeed);
        IERC20(pairQuote).safeTransfer(pair, quoteSeed);
        lp = IPancakeV2Pair(pair).mint(address(locker));
        if (lp == 0) revert InvalidSeed();

        migrated[project] = true;
        pairOf[project] = pair;
        // Unlock makes transfer tax active; the official pair is already seeded and the LP is locked.
        MemeToken(project).unlock();
        try locker.oracle() returns (MemeTwapOracle twap) {
            if (address(twap) != address(0)) {
                try twap.seed(project, pair) {} catch {}
            }
        } catch {}
        emit Migrated(project, pair, tokenSeed, quoteSeed, lp);
    }

    /// @notice Recovers balances left between migrations (donations, over-sent value). Migration itself is atomic.
    function rescue(address asset, address to, uint256 amount) external nonReentrant {
        if (msg.sender != factory) revert Unauthorized();
        if (to == address(0) || amount == 0) revert InvalidSeed();
        if (asset == address(0)) {
            if (address(this).balance < amount) revert InvalidSeed();
            (bool sent,) = payable(to).call{value: amount}("");
            if (!sent) revert InvalidSeed();
        } else {
            if (IERC20(asset).balanceOf(address(this)) < amount) revert InvalidSeed();
            IERC20(asset).safeTransfer(to, amount);
        }
        emit Rescued(asset, to, amount);
    }
}
