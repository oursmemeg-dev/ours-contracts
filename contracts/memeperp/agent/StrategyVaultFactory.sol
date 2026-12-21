// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {StrategyVault} from "./StrategyVault.sol";

/// @notice Factory for deploying EIP-1167 AI Agent StrategyVault clones with dynamic USDC decimals (6 or 18)
/// and mandatory $100 + 5% manager skin-in-the-game seeding.
contract StrategyVaultFactory is ReentrancyGuard {
    using SafeERC20 for IERC20;

    error InvalidAddress();
    error InvalidDecimals();
    error InvalidMetadata();
    error InvalidPerformanceFee();
    error InvalidLockup();
    error InitialDepositBelowMinimum(uint256 provided, uint256 minimum);
    error InitialDepositAboveMaxTvl(uint256 provided, uint256 maxTvl);

    uint16 public constant MAX_PERFORMANCE_FEE_BPS = 2000; // 20%
    uint16 public constant MIN_MANAGER_SHARE_BPS = 500; // 5%
    uint256 public constant MIN_INITIAL_DEPOSIT_USD = 100;
    uint32 public constant MIN_LOCKUP_SECONDS = 60;
    uint32 public constant MAX_LOCKUP_SECONDS = 7 days;

    address public immutable usdc;
    uint8 public immutable usdcDecimals;
    uint256 public immutable oneUsdc;
    address public immutable sequencerVault;
    address public immutable sessionRegistry;
    address public immutable dataStore;
    address public immutable vaultImplementation;

    address[] public allVaults;
    mapping(address => bool) public isVault;
    mapping(address => address[]) public vaultsByManager;

    struct CreateVaultParams {
        string name;
        string symbol;
        string agentSlug;
        uint16 performanceFeeBps; // 0..2000 (default 1000 = 10%)
        uint32 lockupSeconds; // 60..604800 (default 3600 = 1h)
        uint256 maxTvlUsdc; // 0 = unlimited, or cap in raw USDC
        uint256 initialDepositUsdc; // >= 100 * oneUsdc pulled from msg.sender
        address initialSessionKey; // optional: if != address(0), immediately authorizes in TradingSessionRegistry
        uint64 sessionExpiresAt; // used if initialSessionKey != address(0)
    }

    event VaultCreated(
        address indexed vault,
        address indexed manager,
        string name,
        string agentSlug,
        uint16 performanceFeeBps,
        uint32 lockupSeconds,
        uint256 initialDepositUsdc
    );

    constructor(address usdc_, address sequencerVault_, address sessionRegistry_, address dataStore_) {
        if (usdc_ == address(0)) revert InvalidAddress();
        uint8 dec = IERC20Metadata(usdc_).decimals();
        if (dec > 36) revert InvalidDecimals();

        usdc = usdc_;
        usdcDecimals = dec;
        oneUsdc = 10 ** dec;
        sequencerVault = sequencerVault_;
        sessionRegistry = sessionRegistry_;
        dataStore = dataStore_;
        vaultImplementation = address(new StrategyVault());
    }

    function createVault(CreateVaultParams calldata p) external nonReentrant returns (address vault) {
        if (bytes(p.name).length == 0 || bytes(p.symbol).length == 0) revert InvalidMetadata();
        if (p.performanceFeeBps > MAX_PERFORMANCE_FEE_BPS) revert InvalidPerformanceFee();
        if (p.lockupSeconds < MIN_LOCKUP_SECONDS || p.lockupSeconds > MAX_LOCKUP_SECONDS) revert InvalidLockup();

        uint256 minDeposit = MIN_INITIAL_DEPOSIT_USD * oneUsdc;
        if (p.initialDepositUsdc < minDeposit) {
            revert InitialDepositBelowMinimum(p.initialDepositUsdc, minDeposit);
        }
        if (p.maxTvlUsdc > 0 && p.initialDepositUsdc > p.maxTvlUsdc) {
            revert InitialDepositAboveMaxTvl(p.initialDepositUsdc, p.maxTvlUsdc);
        }

        vault = Clones.clone(vaultImplementation);
        allVaults.push(vault);
        isVault[vault] = true;
        vaultsByManager[msg.sender].push(vault);

        IERC20(usdc).safeTransferFrom(msg.sender, vault, p.initialDepositUsdc);
        uint256 funded = IERC20(usdc).balanceOf(vault);
        if (funded < minDeposit) revert InitialDepositBelowMinimum(funded, minDeposit);

        StrategyVault.InitParams memory initP;
        initP.factory = address(this);
        initP.manager = msg.sender;
        initP.usdc = usdc;
        initP.usdcDecimals = usdcDecimals;
        initP.sequencerVault = sequencerVault;
        initP.sessionRegistry = sessionRegistry;
        initP.dataStore = dataStore;
        initP.name = p.name;
        initP.symbol = p.symbol;
        initP.agentSlug = p.agentSlug;
        initP.performanceFeeBps = p.performanceFeeBps;
        initP.lockupSeconds = p.lockupSeconds;
        initP.maxTvlUsdc = p.maxTvlUsdc;
        initP.initialDepositUsdc = funded;
        initP.initialSessionKey = p.initialSessionKey;
        initP.sessionExpiresAt = p.sessionExpiresAt;
        StrategyVault(vault).initialize(initP);

        emit VaultCreated(
            vault,
            msg.sender,
            p.name,
            p.agentSlug,
            p.performanceFeeBps,
            p.lockupSeconds,
            funded
        );
    }

    function allVaultsCount() external view returns (uint256) {
        return allVaults.length;
    }

    function getVaults(uint256 offset, uint256 limit) external view returns (address[] memory list) {
        uint256 total = allVaults.length;
        if (offset >= total || limit == 0) return new address[](0);
        uint256 end = offset + limit;
        if (end > total) end = total;
        uint256 len = end - offset;
        list = new address[](len);
        for (uint256 i; i < len; ++i) {
            list[i] = allVaults[offset + i];
        }
    }

    function getManagerVaults(address manager) external view returns (address[] memory) {
        return vaultsByManager[manager];
    }
}
