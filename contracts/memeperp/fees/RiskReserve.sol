// SPDX-License-Identifier: GPL-2.0-or-later

pragma solidity ^0.8.0;

import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "../../data/DataStore.sol";
import "../../data/Keys.sol";
import "../../event/EventEmitter.sol";
import "../../market/Market.sol";
import "../../market/MarketToken.sol";
import "../../market/MarketUtils.sol";
import "../../market/MarketStoreUtils.sol";

// Platform risk reserve. Every profitable position decrease pays RISK_RESERVE_FEE_FACTOR of its
// profit (1% to start, at most 4%, per market), and every liquidation routes its 0.2% platform share
// (half of the 0.4% non-keeper share of the 0.5% liquidation fee) straight here too. Fees are sent here at the close itself
// (DataStore RISK_RESERVE_RECEIVER = this contract); without that key they wait in Keys.riskReserveAmountKey(market)
// inside the market token and anyone can collect it here. The owner (the platform multisig on mainnet) can put it back into any USDC market's pool at
// once, as a backstop for the worst case (bad debt, a pool paying out more than it holds); any other withdrawal is
// queued and public for WITHDRAWAL_DELAY first. Needs the CONTROLLER role (DataStore writes, MarketToken.transferOut).
contract RiskReserve is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant WITHDRAWAL_DELAY = 3 days;

    DataStore public immutable dataStore;
    EventEmitter public immutable eventEmitter;
    IERC20 public immutable usdc;

    struct Withdrawal {
        address to;
        uint256 amount;
        uint256 executableAt;
    }
    Withdrawal[] public withdrawals;
    // Cover is instant, so it may only return to a market what that market paid in; anything else
    // waits out WITHDRAWAL_DELAY through queueWithdrawal. Stops "new market, only LP, cover, withdraw".
    mapping(address => uint256) public collectedFrom;
    mapping(address => uint256) public coveredTo;

    error RiskReserveZeroAddress();
    error RiskReserveUnsupportedMarket(address market);
    error RiskReserveTooEarly(uint256 id, uint256 executableAt);
    error RiskReserveNoWithdrawal(uint256 id);
    error RiskReserveCoverAboveContribution(address market, uint256 amount, uint256 available);

    event RiskReserveCollected(address indexed market, uint256 usdc);
    event RiskReserveCovered(address indexed market, uint256 usdc, string reason);
    event RiskReserveWithdrawalQueued(uint256 indexed id, address indexed to, uint256 usdc, uint256 executableAt, string reason);
    event RiskReserveWithdrawalExecuted(uint256 indexed id, address indexed to, uint256 usdc);
    event RiskReserveWithdrawalCancelled(uint256 indexed id);

    constructor(DataStore _dataStore, EventEmitter _eventEmitter, IERC20 _usdc, address owner_) {
        if (address(_dataStore) == address(0) || address(_eventEmitter) == address(0) || address(_usdc) == address(0) || owner_ == address(0)) {
            revert RiskReserveZeroAddress();
        }
        dataStore = _dataStore;
        eventEmitter = _eventEmitter;
        usdc = _usdc;
        _transferOwnership(owner_);
    }

    // USDC held here plus what the markets hold for it
    function total(address[] calldata markets) external view returns (uint256 amount) {
        amount = usdc.balanceOf(address(this));
        for (uint256 i; i < markets.length; ++i) amount += pending(markets[i]);
    }

    function pending(address market) public view returns (uint256) {
        return dataStore.getUint(Keys.riskReserveAmountKey(market));
    }

    // anyone: moves the market's reserve fees here
    function collect(address market) public nonReentrant returns (uint256 amount) {
        amount = pending(market);
        if (amount == 0) { return 0; }
        dataStore.setUint(Keys.riskReserveAmountKey(market), 0);
        collectedFrom[market] += amount;
        MarketToken(payable(market)).transferOut(address(usdc), address(this), amount);
        emit RiskReserveCollected(market, amount);
    }

    // owner: adds USDC to a single-token USDC market's pool (its LPs' value), effective at once, up to what the
    // market itself has paid into the reserve
    function cover(address market, uint256 amount, string calldata reason) external onlyOwner nonReentrant {
        Market.Props memory props = MarketStoreUtils.get(dataStore, market);
        if (props.marketToken == address(0) || props.longToken != address(usdc) || props.shortToken != address(usdc)) {
            revert RiskReserveUnsupportedMarket(market);
        }
        // contributions = collected from the market's pending amount + sent straight here at the close / liquidation
        // (ProfitHaircutUtils and LiquidationFeeUtils record those under RISK_RESERVE_DIRECT_CONTRIBUTION)
        uint256 contributed = collectedFrom[market]
            + dataStore.getUint(keccak256(abi.encode(keccak256(abi.encode("RISK_RESERVE_DIRECT_CONTRIBUTION")), market)));
        uint256 available = contributed > coveredTo[market] ? contributed - coveredTo[market] : 0;
        if (amount > available) revert RiskReserveCoverAboveContribution(market, amount, available);
        coveredTo[market] += amount;
        usdc.safeTransfer(market, amount);
        MarketUtils.applyDeltaToPoolAmount(dataStore, eventEmitter, props, address(usdc), int256(amount));
        MarketUtils.validateMarketTokenBalance(dataStore, market);
        emit RiskReserveCovered(market, amount, reason);
    }

    // owner: any other use waits WITHDRAWAL_DELAY, in public
    function queueWithdrawal(address to, uint256 amount, string calldata reason) external onlyOwner returns (uint256 id) {
        if (to == address(0)) revert RiskReserveZeroAddress();
        id = withdrawals.length;
        uint256 executableAt = block.timestamp + WITHDRAWAL_DELAY;
        withdrawals.push(Withdrawal(to, amount, executableAt));
        emit RiskReserveWithdrawalQueued(id, to, amount, executableAt, reason);
    }

    function cancelWithdrawal(uint256 id) external onlyOwner {
        if (id >= withdrawals.length || withdrawals[id].to == address(0)) revert RiskReserveNoWithdrawal(id);
        delete withdrawals[id];
        emit RiskReserveWithdrawalCancelled(id);
    }

    function executeWithdrawal(uint256 id) external onlyOwner nonReentrant {
        if (id >= withdrawals.length || withdrawals[id].to == address(0)) revert RiskReserveNoWithdrawal(id);
        Withdrawal memory w = withdrawals[id];
        if (block.timestamp < w.executableAt) revert RiskReserveTooEarly(id, w.executableAt);
        delete withdrawals[id];
        usdc.safeTransfer(w.to, w.amount);
        emit RiskReserveWithdrawalExecuted(id, w.to, w.amount);
    }
}
