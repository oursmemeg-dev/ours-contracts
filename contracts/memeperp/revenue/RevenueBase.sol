// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ProjectRegistry} from "./ProjectRegistry.sol";
import {ExecutionGuard} from "./ExecutionGuard.sol";
import {RevenueTypes as T, ISwapAdapter, IFeePool} from "./IRevenue.sol";

interface IRevenueSequencerVault {
    function depositFor(address token, uint256 amount, address account) external;
    function autoDepositDisabled(address account) external view returns (bool);
    function autoDepositOptIn(address account) external view returns (bool);
}

abstract contract RevenueBase is ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    error Unauthorized();
    error Invalid();
    error Insufficient();
    error TransferMismatch();
    error BadPlan();

    event VaultCredited(address indexed account, address indexed asset, address indexed vault, uint256 amount);

    ProjectRegistry public immutable registry;
    mapping(address => uint256) public totalLiability;
    mapping(bytes32 => bool) public usedNonces;

    bytes32 public constant PLAN_TYPEHASH = keccak256(
        "ExecutionPlan(address project,uint64 policyVersion,uint8 purpose,address adapter,bytes32 routeHash,address assetIn,address assetOut,uint256 maxAmountIn,uint256 minAmountOut,uint64 deadline,uint256 nonce,uint64 signerEpoch)"
    );

    constructor(ProjectRegistry r, string memory name) EIP712(name, "1") {
        if (address(r).code.length == 0) revert Invalid();
        registry = r;
    }

    receive() external payable {}

    modifier executor(address project) {
        if (!registry.canExecute(project, _revenueSender())) revert Unauthorized();
        _;
    }

    /// @dev Only the currently selected settlement router may forward an authenticated original caller.
    function _revenueSender() internal view returns (address sender) {
        if (msg.sender == registry.settlementRouter() && msg.data.length >= 20) {
            assembly ("memory-safe") {
                sender := shr(96, calldataload(sub(calldatasize(), 20)))
            }
        } else {
            sender = msg.sender;
        }
    }

    function _requiresExecutionGuard() internal pure virtual returns (bool) {
        return true;
    }

    /// @dev A strategy that skips the full guard (spend caps, cooldown) can still require its price floor,
    /// so a leaked quote signer cannot sign a plan with a near-zero minOut and sandwich it. The floor comes from the
    /// guard's independent reporter reference, never from the quote signer.
    /// The floor applies once the guard owner has set a price rule for the pair (e.g., one per project's meme/quote
    /// pair on mainnet); with a rule set and no fresh reference the swap reverts.
    function _requiresPriceFloor() internal pure virtual returns (bool) {
        return false;
    }

    function _hasPriceRule(ExecutionGuard guard, address assetIn, address assetOut) private view returns (bool) {
        if (address(guard) == address(0)) return false;
        (, uint32 maxAge,) = guard.priceRules(guard.pairId(assetIn, assetOut));
        return maxAge != 0;
    }

    function _policy(address project, uint64 version) internal view returns (T.PolicyVersion memory p) {
        p = registry.policyAt(project, version);
        if (p.effectiveAt > block.timestamp) revert Invalid();
    }

    function _collectBudget(address project, address asset, uint64 version) internal returns (uint256 amount) {
        _policy(project, version);
        if (!registry.canExecuteStrategy(project, address(this))) revert Unauthorized();
        uint256 before_ = _balance(asset);
        amount = IFeePool(registry.feePool()).claimStrategyBudget(project, asset, version);
        if (amount == 0 || _balance(asset) != before_ + amount) revert TransferMismatch();
        totalLiability[asset] += amount;
    }

    function _balance(address asset) internal view returns (uint256) {
        return asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
    }

    function _receiveExact(address asset, uint256 amount) internal {
        if (amount == 0) revert Invalid();
        if (asset == address(0)) {
            if (msg.value != amount) revert TransferMismatch();
        } else {
            if (msg.value != 0) revert TransferMismatch();
            uint256 before_ = _balance(asset);
            IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
            if (_balance(asset) != before_ + amount) revert TransferMismatch();
        }
        totalLiability[asset] += amount;
    }

    function _send(address asset, address to, uint256 amount) internal {
        if (amount == 0) return;
        totalLiability[asset] -= amount;
        if (asset == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TransferMismatch();
        } else {
            uint256 beforeSelf = _balance(asset);
            uint256 beforeTo = IERC20(asset).balanceOf(to);
            IERC20(asset).safeTransfer(to, amount);
            if (_balance(asset) + amount != beforeSelf || IERC20(asset).balanceOf(to) != beforeTo + amount) {
                revert TransferMismatch();
            }
        }
    }

    /// @dev Deposits a user's USDC revenue directly into their SequencerVault in a single transaction; only registry.vaultAsset() is allowed.
    function _sendToVault(address asset, address account, uint256 amount) internal {
        if (amount == 0) return;
        address vault = registry.sequencerVault();
        if (vault == address(0) || asset == address(0) || asset != registry.vaultAsset()) revert Invalid();
        totalLiability[asset] -= amount;
        uint256 beforeSelf = _balance(asset);
        IERC20(asset).forceApprove(vault, amount);
        IRevenueSequencerVault(vault).depositFor(asset, amount, account);
        if (_balance(asset) + amount != beforeSelf) revert TransferMismatch();
        IERC20(asset).forceApprove(vault, 0);
        emit VaultCredited(account, asset, vault, amount);
    }

    /// @dev Automatically deposits USDC revenue into the user's SequencerVault on settlement; returns false to fall back to accrual if no vault is configured, the asset is not USDC, a non-EOA/non-EIP-7702 contract has not explicitly opted in, the user disabled auto-deposit, or the deposit fails.
    function _trySendToVault(address asset, address account, uint256 amount) internal returns (bool) {
        if (amount == 0 || asset == address(0) || account == address(0)) return false;
        address vault = registry.sequencerVault();
        if (vault == address(0) || asset != registry.vaultAsset()) return false;
        if (!_isEoaOrEip7702(account)) {
            try IRevenueSequencerVault(vault).autoDepositOptIn(account) returns (bool optedIn) {
                if (!optedIn) return false;
            } catch {
                return false;
            }
        }
        try IRevenueSequencerVault(vault).autoDepositDisabled(account) returns (bool disabled) {
            if (disabled) return false;
        } catch {
            return false;
        }
        uint256 beforeSelf = _balance(asset);
        IERC20(asset).forceApprove(vault, amount);
        try IRevenueSequencerVault(vault).depositFor(asset, amount, account) {
            IERC20(asset).forceApprove(vault, 0);
            if (_balance(asset) + amount != beforeSelf) revert TransferMismatch();
            totalLiability[asset] -= amount;
            emit VaultCredited(account, asset, vault, amount);
            return true;
        } catch {
            IERC20(asset).forceApprove(vault, 0);
            return false;
        }
    }

    function _isEoaOrEip7702(address account) private view returns (bool) {
        uint256 size = account.code.length;
        if (size == 0) return true;
        if (size != 23) return false;
        uint256 word;
        assembly ("memory-safe") {
            extcodecopy(account, 0, 0, 23)
            word := mload(0)
        }
        return word >> 232 == 0xef0100;
    }

    function planDigest(T.ExecutionPlan calldata p) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    PLAN_TYPEHASH,
                    p.project,
                    p.policyVersion,
                    uint8(p.purpose),
                    p.adapter,
                    p.routeHash,
                    p.assetIn,
                    p.assetOut,
                    p.maxAmountIn,
                    p.minAmountOut,
                    p.deadline,
                    p.nonce,
                    p.signerEpoch
                )
            )
        );
    }

    function _validSignature(address signer, bytes32 digest, bytes calldata sig) private view returns (bool) {
        if (signer.code.length == 0) {
            (address recovered, ECDSA.RecoverError err) = ECDSA.tryRecover(digest, sig);
            return err == ECDSA.RecoverError.NoError && recovered == signer;
        }
        (bool ok, bytes memory result) = signer.staticcall(abi.encodeCall(IERC1271.isValidSignature, (digest, sig)));
        return ok && result.length >= 32 && abi.decode(result, (bytes4)) == IERC1271.isValidSignature.selector;
    }

    function _swap(
        T.ExecutionPlan calldata p,
        bytes calldata route,
        bytes calldata sig,
        uint8 purpose,
        address expectedIn,
        address expectedOut,
        uint256 available
    ) internal returns (T.ExecutionResult memory result) {
        _policy(p.project, p.policyVersion);
        if (
            !registry.canSwap(p.project, address(this)) || registry.executionPaused(p.project)
                || ((expectedIn == p.project || expectedOut == p.project) && !registry.isTrading(p.project))
                || p.purpose != purpose || p.assetIn != expectedIn || p.assetOut != expectedOut
                || expectedIn == expectedOut || p.maxAmountIn == 0 || p.maxAmountIn > available
                || p.minAmountOut == 0 || p.deadline < block.timestamp
                || p.signerEpoch != registry.signerEpoch() || p.routeHash != keccak256(route)
                || !registry.allowedAdapters(p.adapter)
        ) revert BadPlan();
        // Meme itself is registered by its factory; all other assets must be whitelisted.
        if (
            (expectedIn != p.project && !registry.allowedAssets(expectedIn))
                || (expectedOut != p.project && !registry.allowedAssets(expectedOut))
        ) revert BadPlan();
        // Meme normalization is capped by the signed plan; governance quote caps apply to budget spends.
        if (expectedIn != p.project && p.maxAmountIn > registry.maxBatchInput(expectedIn)) revert BadPlan();
        bytes32 nonceKey = keccak256(abi.encode(p.project, p.nonce, p.signerEpoch));
        if (usedNonces[nonceKey] || !_validSignature(registry.quoteSigner(), planDigest(p), sig)) revert BadPlan();
        ExecutionGuard guard = ExecutionGuard(registry.executionGuard());
        if (_requiresExecutionGuard()) {
            if (address(guard) == address(0)) revert BadPlan();
            guard.validate(p.project, expectedIn, expectedOut, p.maxAmountIn, p.minAmountOut, p.deadline);
        }
        bool floor = !_requiresExecutionGuard() && _requiresPriceFloor() && _hasPriceRule(guard, expectedIn, expectedOut);
        if (floor && p.minAmountOut < guard.minimumOutput(expectedIn, expectedOut, p.maxAmountIn)) revert BadPlan();
        usedNonces[nonceKey] = true;
        uint256 beforeIn = _balance(expectedIn);
        uint256 beforeOut = _balance(expectedOut);
        if (expectedIn != address(0)) IERC20(expectedIn).forceApprove(p.adapter, p.maxAmountIn);
        ISwapAdapter(p.adapter).execute{value: expectedIn == address(0) ? p.maxAmountIn : 0}(
            p.project, expectedIn, expectedOut, p.maxAmountIn, p.minAmountOut, route
        );
        if (expectedIn != address(0)) IERC20(expectedIn).forceApprove(p.adapter, 0);
        uint256 afterIn = _balance(expectedIn);
        uint256 afterOut = _balance(expectedOut);
        if (afterIn > beforeIn || afterOut < beforeOut) revert TransferMismatch();
        result = T.ExecutionResult(beforeIn - afterIn, afterOut - beforeOut);
        if (result.actualSpent == 0 || result.actualSpent > p.maxAmountIn || result.actualReceived < p.minAmountOut) {
            revert BadPlan();
        }
        if (floor && result.actualReceived < guard.minimumOutput(expectedIn, expectedOut, result.actualSpent)) {
            revert BadPlan();
        }
        if (_requiresExecutionGuard()) {
            guard.record(p.project, expectedIn, expectedOut, result.actualSpent, result.actualReceived);
        }
        totalLiability[expectedIn] -= result.actualSpent;
        totalLiability[expectedOut] += result.actualReceived;
    }
}
