// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPancakeV2Factory, IPancakeV2Pair, IPancakeV2Router} from "../interfaces/IPancakeV2.sol";
import {ProjectRegistry} from "../revenue/ProjectRegistry.sol";
import {IFeePool} from "../revenue/IRevenue.sol";
import {MemeTwapOracle} from "../oracle/MemeTwapOracle.sol";
import {FeeAccrual} from "../meme/FeeAccrual.sol";
import {IWNT} from "../interfaces/IWNT.sol";

/// @notice Permanent LP custody. The only write path is a permissionless fee-growth harvest;
/// principal has no withdrawal or transfer entrypoint.
contract LpLocker is FeeAccrual {
    using SafeERC20 for IERC20;

    error Invalid();
    error NotFactory();
    error NotMigrated();
    error TooEarly();
    error BadPrice();
    error AlreadyLocked();
    error PrincipalImpaired();

    struct LockInfo {
        address pair;
        uint256 k0;
        uint256 supply0;
        uint256 lp0;
        uint256 principalValue;
    }

    address public immutable factory;
    address public immutable wnt;
    IPancakeV2Router public immutable router;
    MemeTwapOracle public immutable oracle;
    uint16 public immutable maxSlippageBps;
    uint32 public constant TWAP_WINDOW = 1800;
    /// @notice Maximum share of LP total supply burned in a single harvest() call (default 100 = 1% of pool LP) so
    /// large accumulated LP fees are digested across multiple triggers without deadlocking on `maxSlippageBps`.
    uint16 public maxHarvestPoolBps = 100;
    /// @notice Minimum cooldown between harvests of the same project to prevent single-block loop dumps.
    uint32 public harvestInterval = 5 minutes;

    mapping(address => LockInfo) public locks;
    mapping(address => uint64) public nextHarvestAt;
    /// @notice Graduation tokens locked forever because they cannot enter the pool without lowering its opening price
    mapping(address => uint256) public lockedTokenSupply;

    event Locked(address indexed project, address indexed pair, uint256 lp, uint256 principalValue);
    event TokenSupplyLocked(address indexed project, uint256 amount);
    event HarvestSliceParamsSet(uint16 maxHarvestPoolBps, uint32 harvestInterval);
    event Harvested(
        address indexed project, uint256 lpBurned, uint256 memeSold, uint256 quoteFromBurn, uint256 quoteFromSale
    );

    receive() external payable {}

    constructor(
        ProjectRegistry registry_,
        IPancakeV2Router router_,
        address wnt_,
        MemeTwapOracle oracle_,
        address factory_,
        uint16 maxSlippageBps_
    ) FeeAccrual(registry_) {
        if (
            address(router_).code.length == 0 || address(oracle_).code.length == 0 || factory_ == address(0)
                || wnt_ == address(0) || wnt_.code.length == 0
                || maxSlippageBps_ >= 10_000
        ) revert Invalid();
        router = router_;
        oracle = oracle_;
        factory = factory_;
        wnt = wnt_;
        maxSlippageBps = maxSlippageBps_;
    }

    function _beforeRevenueSweep(address, uint256) internal pure override {}

    function setHarvestSliceParams(uint16 poolBps, uint32 intervalSeconds) external {
        if (msg.sender != revenueRegistry.owner() || poolBps == 0 || poolBps > 5_000 || intervalSeconds == 0) {
            revert Invalid();
        }
        maxHarvestPoolBps = poolBps;
        harvestInterval = intervalSeconds;
        emit HarvestSliceParamsSet(poolBps, intervalSeconds);
    }

    /// @notice Locks the virtual-reserve token remainder permanently: it never enters circulation or the pool.
    function lockTokenSupply(address project, uint256 amount) external {
        if (msg.sender != factory) revert NotFactory();
        if (project == address(0)) revert Invalid();
        if (amount == 0) return;
        IERC20(project).safeTransferFrom(msg.sender, address(this), amount);
        lockedTokenSupply[project] += amount;
        emit TokenSupplyLocked(project, amount);
    }

    /// @notice Called once by the factory after the official pair is seeded and the LP is minted here.
    function lock(address project, address pair, uint256 lp) external {
        if (msg.sender != factory) revert NotFactory();
        if (locks[project].pair != address(0) || lp == 0 || pair.code.length == 0) revert AlreadyLocked();
        (uint112 r0, uint112 r1,) = IPancakeV2Pair(pair).getReserves();
        uint256 supply = IERC20(pair).totalSupply();
        if (r0 == 0 || r1 == 0 || supply == 0 || IERC20(pair).balanceOf(address(this)) < lp) revert Invalid();
        uint256 k0 = uint256(r0) * uint256(r1);
        uint256 principalValue = Math.mulDiv(lp, 2 * Math.sqrt(k0), supply);
        locks[project] = LockInfo(pair, k0, supply, lp, principalValue);
        emit Locked(project, pair, lp, principalValue);
    }

    /// @notice Anyone may harvest; the caller can only tighten the TWAP-derived minimum output.
    function harvest(address project, uint256 minOut, uint256 deadline)
        external
        nonReentrant
        returns (uint256 quoteFromBurn, uint256 quoteFromSale)
    {
        if (deadline < block.timestamp || block.timestamp < nextHarvestAt[project]) revert TooEarly();
        LockInfo memory info = locks[project];
        if (info.pair == address(0)) revert NotMigrated();
        if (!revenueRegistry.isMigrated(project) || !revenueRegistry.isFeeSource(project, address(this))) {
            revert NotMigrated();
        }
        address pair = info.pair;
        address quote = revenueRegistry.quoteAsset(project);
        bool nativeQuote = quote == address(0);
        address pairQuote = nativeQuote ? wnt : quote;
        (uint112 r0, uint112 r1,) = IPancakeV2Pair(pair).getReserves();
        uint256 supply = IERC20(pair).totalSupply();
        uint256 lp = IERC20(pair).balanceOf(address(this));
        if (r0 == 0 || r1 == 0 || supply == 0 || lp == 0) return (0, 0);

        uint256 rootK = Math.sqrt(uint256(r0) * uint256(r1));
        uint256 value = 2 * rootK;
        if (value == 0) revert BadPrice();
        // Account for protocol-fee LP that PancakePair._mintFee will mint inside burn(), and round targetLp up
        // (+3 wei principal buffer for integer sqrt truncation) so burning LP never touches locked principal.
        uint256 postSupply = supply + _pendingProtocolFeeLp(pair, rootK, supply);
        uint256 targetLp = Math.mulDiv(info.principalValue + 3, postSupply, value, Math.Rounding.Up);
        if (lp <= targetLp) return (0, 0);
        uint256 burnLp = lp - targetLp;
        uint256 maxBurnLp = (postSupply * maxHarvestPoolBps) / 10_000;
        if (maxBurnLp > 0 && burnLp > maxBurnLp) {
            burnLp = maxBurnLp;
        }
        nextHarvestAt[project] = uint64(block.timestamp + harvestInterval);

        IERC20(pair).safeTransfer(pair, burnLp);
        uint256 memeBefore = IERC20(project).balanceOf(address(this));
        uint256 quoteBefore = IERC20(pairQuote).balanceOf(address(this));
        (uint256 amount0, uint256 amount1) = IPancakeV2Pair(pair).burn(address(this));
        {
            (uint112 r0After, uint112 r1After,) = IPancakeV2Pair(pair).getReserves();
            uint256 supplyAfter = IERC20(pair).totalSupply();
            uint256 lpAfter = IERC20(pair).balanceOf(address(this));
            if (r0After == 0 || r1After == 0 || supplyAfter == 0) revert PrincipalImpaired();
            uint256 remainingPrincipal =
                Math.mulDiv(lpAfter, 2 * Math.sqrt(uint256(r0After) * uint256(r1After)), supplyAfter);
            if (remainingPrincipal < info.principalValue) revert PrincipalImpaired();
        }
        bool tokenIs0 = IPancakeV2Pair(pair).token0() == project;
        uint256 memeOut = tokenIs0 ? amount0 : amount1;
        quoteFromBurn = tokenIs0 ? amount1 : amount0;
        if (memeOut != IERC20(project).balanceOf(address(this)) - memeBefore) revert Invalid();
        if (quoteFromBurn != IERC20(pairQuote).balanceOf(address(this)) - quoteBefore) revert Invalid();

        if (memeOut != 0) {
            uint256 twap = oracle.twapE36Covered(project, TWAP_WINDOW);
            uint256 expected = Math.mulDiv(memeOut, twap, 1e36);
            uint256 contractMin = Math.mulDiv(expected, 10_000 - maxSlippageBps, 10_000);
            uint256 effectiveMin = minOut > contractMin ? minOut : contractMin;
            if (effectiveMin == 0) revert BadPrice();
            address[] memory path = new address[](2);
            path[0] = project;
            path[1] = pairQuote;
            IERC20(project).forceApprove(address(router), memeOut);
            uint256 beforeSale = IERC20(pairQuote).balanceOf(address(this));
            router.swapExactTokensForTokens(memeOut, effectiveMin, path, address(this), deadline);
            IERC20(project).forceApprove(address(router), 0);
            quoteFromSale = IERC20(pairQuote).balanceOf(address(this)) - beforeSale;
            if (quoteFromSale < effectiveMin) revert BadPrice();
        }

        uint256 totalQuote = quoteFromBurn + quoteFromSale;
        if (totalQuote != 0) {
            address pool = revenueRegistry.feePool();
            uint64 version = revenueRegistry.currentVersion(project);
            if (nativeQuote) {
                IWNT(wnt).withdraw(totalQuote);
                IFeePool(pool).creditFees{value: totalQuote}(project, address(0), version, totalQuote);
            } else {
                IERC20(pairQuote).forceApprove(pool, totalQuote);
                IFeePool(pool).creditFees(project, pairQuote, version, totalQuote);
                IERC20(pairQuote).forceApprove(pool, 0);
            }
        }
        try oracle.record(project) {} catch {}
        emit Harvested(project, burnLp, memeOut, quoteFromBurn, quoteFromSale);
    }

    /// @dev Upper-bounds the protocol-fee LP that `pair.burn()` will mint to `factory.feeTo()` before redeeming.
    /// Supports Pancake V1 / BSC Testnet (20 bps total, 1:3 protocol/LP), Pancake V2 Mainnet (25 bps, 8:17),
    /// and Uniswap V2 (30 bps, 1:5).
    function _pendingProtocolFeeLp(address pair, uint256 rootK, uint256 supply) private view returns (uint256) {
        address pairFactory;
        try IPancakeV2Pair(pair).factory() returns (address f) {
            pairFactory = f;
        } catch {
            return 0;
        }
        if (pairFactory == address(0)) return 0;
        address feeTo;
        try IPancakeV2Factory(pairFactory).feeTo() returns (address ft) {
            feeTo = ft;
        } catch {
            return 0;
        }
        if (feeTo == address(0)) return 0;
        uint256 kLast;
        try IPancakeV2Pair(pair).kLast() returns (uint256 kl) {
            kLast = kl;
        } catch {
            return 0;
        }
        if (kLast == 0) return 0;
        uint256 rootKLast = Math.sqrt(kLast);
        if (rootK <= rootKLast) return 0;

        uint256 numMul = 8;
        uint256 rootKMul = 17;
        try router.getAmountOut(10_000, 1e18, 1e18) returns (uint256 out) {
            uint256 feeBps = out < 10_000 ? 9_999 - out : 0;
            if (feeBps == 20) {
                numMul = 1;
                rootKMul = 3;
            } else if (feeBps == 25) {
                numMul = 8;
                rootKMul = 17;
            } else if (feeBps == 30) {
                numMul = 1;
                rootKMul = 5;
            } else {
                numMul = 1;
                rootKMul = 1;
            }
        } catch {
            numMul = 1;
            rootKMul = 1;
        }
        uint256 denominator = rootK * rootKMul + rootKLast * numMul;
        return Math.mulDiv(supply, (rootK - rootKLast) * numMul, denominator, Math.Rounding.Up);
    }
}
