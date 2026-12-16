// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PlatformTreasury} from "./PlatformTreasury.sol";
import {UsdPriceSource} from "../UsdPriceSource.sol";
import {RevenueTypes as T, ISwapAdapter} from "../IRevenue.sol";

interface IPlatformBurnable {
    function burn(uint256 amount) external;
}

/// @notice 48% platform bucket. Buys and burns the platform token when one is configured;
/// otherwise the bucket stays in the treasury and rolls over.
contract PlatformBuyback is Ownable2Step, ReentrancyGuard, EIP712 {
    using SafeERC20 for IERC20;

    error Invalid();
    error Unauthorized();
    error BadPlan();
    error TransferMismatch();
    error TooEarly();

    struct BuybackPlan {
        address assetIn;
        address assetOut;
        address adapter;
        bytes32 routeHash;
        uint256 maxAmountIn;
        uint256 minAmountOut;
        uint64 deadline;
        uint256 nonce;
        uint64 signerEpoch;
    }

    bytes32 public constant BUYBACK_TYPEHASH = keccak256(
        "BuybackPlan(address assetIn,address assetOut,address adapter,bytes32 routeHash,uint256 maxAmountIn,uint256 minAmountOut,uint64 deadline,uint256 nonce,uint64 signerEpoch)"
    );

    PlatformTreasury public immutable treasury;
    address public platformToken;
    address public adapter;
    UsdPriceSource public priceSource;
    address public quoteSigner;
    uint64 public signerEpoch = 1;
    bool public paused;
    uint256 public usdCap = 5000e18;
    uint64 public maxPriceAge = 3600;
    // executeBuyback is open to anyone holding a signed plan and has no price floor of its own, so a
    // leaked quote signer could sign plans with a near-zero minOut and sandwich one after another. One execution
    // per interval bounds that to usdCap per interval until the owner pauses or replaces the signer.
    uint64 public minInterval = 1 hours;
    uint64 public lastExecutedAt;
    uint256 public totalSpent;
    uint256 public totalBurned;
    mapping(address => uint256) public budget;
    mapping(bytes32 => bool) public usedNonces;

    event PlatformTokenSet(address indexed token);
    event AdapterSet(address indexed adapter);
    event PriceSourceSet(address indexed source);
    event BuybackLimitSet(uint256 usdCap, uint64 maxPriceAge);
    event SignerSet(address indexed signer, uint64 epoch);
    event PauseSet(bool paused);
    event MinIntervalSet(uint64 minInterval);
    event BudgetCollected(address indexed asset, uint256 amount);
    event BuybackExecuted(uint256 indexed nonce, uint256 spent, uint256 burned);

    constructor(PlatformTreasury t, UsdPriceSource source, address signer) Ownable() EIP712("MemePerp PlatformBuyback", "1") {
        if (address(t).code.length == 0 || address(source).code.length == 0 || signer == address(0)) revert Invalid();
        treasury = t;
        priceSource = source;
        quoteSigner = signer;
        _transferOwnership(msg.sender);
    }

    receive() external payable {}

    function renounceOwnership() public override onlyOwner {
        revert Invalid();
    }

    function feePool() external view returns (address) {
        return address(treasury.feePool());
    }

    /// @notice One-time platform token binding. Before this call the 48% bucket simply rolls over.
    function setPlatformToken(address token) external onlyOwner {
        if (platformToken != address(0) || token == address(0) || token.code.length == 0) revert Invalid();
        platformToken = token;
        emit PlatformTokenSet(token);
    }

    function setAdapter(address adapter_) external onlyOwner {
        if (adapter_.code.length == 0) revert Invalid();
        adapter = adapter_;
        emit AdapterSet(adapter_);
    }

    function setPriceSource(UsdPriceSource source) external onlyOwner {
        if (address(source).code.length == 0) revert Invalid();
        priceSource = source;
        emit PriceSourceSet(address(source));
    }

    function setBuybackLimit(uint256 cap, uint64 age) external onlyOwner {
        if (cap == 0 || age == 0) revert Invalid();
        usdCap = cap;
        maxPriceAge = age;
        emit BuybackLimitSet(cap, age);
    }

    function setMinInterval(uint64 interval) external onlyOwner {
        if (interval == 0) revert Invalid();
        minInterval = interval;
        emit MinIntervalSet(interval);
    }

    function setQuoteSigner(address signer) external onlyOwner {
        if (signer == address(0)) revert Invalid();
        quoteSigner = signer;
        ++signerEpoch;
        emit SignerSet(signer, signerEpoch);
    }

    function setPaused(bool value) external onlyOwner {
        paused = value;
        emit PauseSet(value);
    }

    function collectBudget(address asset) external nonReentrant returns (uint256 amount) {
        uint256 before_ = _balance(asset);
        amount = treasury.claimBudget(asset);
        if (_balance(asset) != before_ + amount) revert TransferMismatch();
        budget[asset] += amount;
        emit BudgetCollected(asset, amount);
    }

    function executionLimit(address asset) public view returns (uint256) {
        (uint256 usd18, uint64 at) = priceSource.price(asset);
        if (usd18 == 0 || at == 0 || at > block.timestamp || block.timestamp - at > maxPriceAge) revert Invalid();
        uint8 decimals_ = asset == address(0) ? 18 : IERC20Metadata(asset).decimals();
        if (decimals_ > 18) revert Invalid();
        return Math.min(budget[asset], Math.mulDiv(usdCap, 10 ** decimals_, usd18));
    }

    function buybackDigest(BuybackPlan calldata p) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    BUYBACK_TYPEHASH,
                    p.assetIn,
                    p.assetOut,
                    p.adapter,
                    p.routeHash,
                    p.maxAmountIn,
                    p.minAmountOut,
                    p.deadline,
                    p.nonce,
                    p.signerEpoch
                )
            )
        );
    }

    function executeBuyback(BuybackPlan calldata p, bytes calldata route, bytes calldata signature)
        external
        nonReentrant
        returns (T.ExecutionResult memory result)
    {
        if (paused || treasury.strategyPaused(address(this))) revert BadPlan();
        if (block.timestamp < uint256(lastExecutedAt) + minInterval) revert TooEarly();
        lastExecutedAt = uint64(block.timestamp);
        address token = platformToken;
        if (token == address(0) || p.assetOut != token || p.assetIn == token) revert BadPlan();
        uint256 limit = executionLimit(p.assetIn);
        if (p.maxAmountIn == 0 || p.maxAmountIn > limit) revert BadPlan();
        if (
            p.adapter != adapter || p.adapter == address(0) || p.deadline < block.timestamp
                || p.signerEpoch != signerEpoch || p.routeHash != keccak256(route) || p.maxAmountIn == 0
                || p.minAmountOut == 0
        ) revert BadPlan();
        bytes32 nonceKey = keccak256(abi.encode(p.nonce, p.signerEpoch));
        if (usedNonces[nonceKey] || !_validSignature(buybackDigest(p), signature)) revert BadPlan();
        usedNonces[nonceKey] = true;

        bool nativeIn = p.assetIn == address(0);
        uint256 beforeIn = _balance(p.assetIn);
        uint256 beforeOut = IERC20(token).balanceOf(address(this));
        if (!nativeIn) IERC20(p.assetIn).forceApprove(p.adapter, p.maxAmountIn);
        ISwapAdapter(p.adapter).execute{value: nativeIn ? p.maxAmountIn : 0}(
            address(this), p.assetIn, token, p.maxAmountIn, p.minAmountOut, route
        );
        if (!nativeIn) IERC20(p.assetIn).forceApprove(p.adapter, 0);

        uint256 afterIn = _balance(p.assetIn);
        if (afterIn > beforeIn) revert TransferMismatch();
        result = T.ExecutionResult(beforeIn - afterIn, IERC20(token).balanceOf(address(this)) - beforeOut);
        if (result.actualSpent == 0 || result.actualSpent > p.maxAmountIn || result.actualReceived < p.minAmountOut) {
            revert TransferMismatch();
        }
        budget[p.assetIn] -= result.actualSpent;
        uint256 balance = IERC20(token).balanceOf(address(this));
        uint256 supply = IERC20(token).totalSupply();
        IPlatformBurnable(token).burn(result.actualReceived);
        if (IERC20(token).balanceOf(address(this)) + result.actualReceived != balance
            || IERC20(token).totalSupply() + result.actualReceived != supply) revert TransferMismatch();
        totalSpent += result.actualSpent;
        totalBurned += result.actualReceived;
        emit BuybackExecuted(p.nonce, result.actualSpent, result.actualReceived);
    }

    function _validSignature(bytes32 digest, bytes calldata sig) private view returns (bool) {
        address signer = quoteSigner;
        if (signer.code.length == 0) {
            (address recovered, ECDSA.RecoverError err) = ECDSA.tryRecover(digest, sig);
            return err == ECDSA.RecoverError.NoError && recovered == signer;
        }
        (bool ok, bytes memory result) = signer.staticcall(abi.encodeCall(IERC1271.isValidSignature, (digest, sig)));
        return ok && result.length >= 32 && abi.decode(result, (bytes4)) == IERC1271.isValidSignature.selector;
    }

    function _balance(address asset) private view returns (uint256) {
        return asset == address(0) ? address(this).balance : IERC20(asset).balanceOf(address(this));
    }
}
