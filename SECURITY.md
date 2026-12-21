# Security Map

Each row names a risk users face on a perpetual + Meme launch platform and the contract that addresses it. Descriptions follow the in-code documentation of each contract.

## Rug pulls and liquidity removal

| Risk | How it is handled | Contract |
|---|---|---|
| Creator pulls Meme liquidity after graduation | At graduation the curve's final reserves seed the official PancakeSwap V2 pair in the same launch transaction, and the LP tokens are locked. The locker has no withdrawal or transfer entrypoint for principal; the only write path is a permissionless fee harvest. | `memeperp/meme/Migrator.sol`, `memeperp/meme/LpLocker.sol` |
| Creator withdraws perp LP seed without warning | Creator LP (OLP or OLV) is held by a per-market / per-project vault, so the creator cannot withdraw directly. Withdrawals need a 7-day public notice; the emergency admin can only return an account's tokens to that same account after a public delay. | `memeperp/vault/OlpLockVault.sol`, `memeperp/vault/OlvLockVault.sol` |
| Curve math manipulated | Constant-product curve math with reserves and fee passed explicitly; versioned revenue is kept out of the reserves. | `memeperp/libraries/BondingCurveMath.sol`, `memeperp/meme/CurvePool.sol` |

## Fees, revenue and treasury

| Risk | How it is handled | Contract |
|---|---|---|
| Fee pool drained by strategy code | The fee pool custodies fees and allocates budgets without calling strategy code. | `memeperp/revenue/FeePool.sol` |
| Settlement used to call arbitrary contracts | Settlement is atomic and permissionless, with no arbitrary targets, approvals, delegatecall or custody. | `memeperp/revenue/SettlementRouter.sol` |
| Protocol swaps executed at a manipulated price | Protocol swaps pass fail-closed price and aggregate spending checks; buybacks have a fixed USD execution cap and an independent on-chain `MemeTwapOracle` fallback floor (`TwapFlooredRevenueBase`) bounding blast radius even if the off-chain quote signer is compromised. | `memeperp/revenue/ExecutionGuard.sol`, `memeperp/revenue/TwapFlooredRevenueBase.sol`, `memeperp/revenue/CappedBuyback.sol` |
| Fee split changed silently | Launch identity and fee policies are append-only; platform allocation weights are frozen per version and new rules need a new version. | `memeperp/revenue/ProjectRegistry.sol`, `memeperp/revenue/platform/PlatformTreasury.sol` |
| Creator income sent elsewhere | Each project has a fixed recipient and only that wallet can claim its income. | `memeperp/revenue/CreatorStrategy.sol` |
| Off-chain partner attribution hijacking or unbounded rebates | Partner channel rebates settle on-chain via EIP-712 wallet-signed bindings or per-order signed `dataList[0]` tags (`"OURS"` prefix), with hard single-channel (`<= 20%`) and combined (`<= 30%`) ceilings independent of the platform share. | `memeperp/fees/ChannelRebateVault.sol`, `memeperp/interfaces/IChannelRebateVault.sol` |
| Opaque campaign reward custody or double-claiming | Campaign funds sit in a dedicated on-chain vault with per-campaign funding/claim accounting, epoch caps, and optional Merkle proof self-claiming. | `memeperp/revenue/campaign/CampaignRewardVault.sol` |

## Holder dividends and mining rewards

| Risk | How it is handled | Contract |
|---|---|---|
| Dust or flash-held balances farming dividends | Coin-day weight accrues per incoming batch over time (7-day, 1.2x daily compounding); any sell or outbound transfer resets the sender's weight to zero. | `memeperp/revenue/CoinDaysWeights.sol`, `memeperp/revenue/CoinDaysDividend.sol` |
| Dividends for imported tokens without transfer hooks | Merkle-based dividend distribution. | `memeperp/revenue/MerkleDividend.sol` |
| Loss-mining rewards dumped immediately | Rewards settle T+1 and vest linearly; selling or transferring out during vesting keeps matured rewards and slashes 50% of unvested rewards. | `memeperp/mining/LossMining.sol`, `memeperp/mining/LossMiningBase.sol`, `memeperp/mining/LossMiningOps.sol` |
| Hedged or mirrored accounts farming rewards | A guardian can void unpaid rewards of farmed account-days; the tokens stay in the pool, so a stolen guardian key can delay rewards but not take them. Only the multisig owner restores a voided day or replaces the guardian. | `memeperp/mining/MiningWarden.sol` |

## Trading funds and session keys

| Risk | How it is handled | Contract |
|---|---|---|
| Withdrawing margin to dodge an unfavourable fill | Collateral sits in the margin vault until the batch settles. A withdrawal is either co-signed by a dedicated withdraw key (releasing only balance not reserved by unsettled orders) or requested on-chain and executed after a delay. | `memeperp/sequencer/SequencerVault.sol` |
| Leaked one-click trading key | A session key expires within at most 30 days and may only sign sequenced market orders whose receiver is the account itself, with a capped service fee. Users can revoke one session or all sessions, also by signature. | `memeperp/sequencer/TradingSessionRegistry.sol` |

## Bad debt and emergencies

| Risk | How it is handled | Contract |
|---|---|---|
| Pool paying out more than it holds | Profitable closes and liquidations fund a risk reserve. Instant cover can only return to a market what that market paid in; any other withdrawal is queued publicly first. | `memeperp/fees/RiskReserve.sol` |
| Admin key locking users in | Two-tier pause: guardians can only stop actions that add risk (opening, swapping, depositing); pausing exits (decrease orders, withdrawals) is reserved to the multisig owner. The pauser can only set feature-disable flags and never the market-disable flag, which would also stop liquidations. | `memeperp/risk/EmergencyPauser.sol` |
| Instant parameter changes by admins | Config changes go through timelock controllers; roles are managed in a central role store. | `config/ConfigTimelockController.sol`, `config/TimelockConfig.sol`, `gov/GovTimelockController.sol`, `role/` |

## Prices

| Risk | How it is handled | Contract |
|---|---|---|
| Meme price manipulated within one block | Per-project TWAP over the official PancakeSwap V2 pair's cumulative prices. | `memeperp/oracle/MemeTwapOracle.sol` |
| Forged perp price updates | Pyth Lazer signed price payloads are verified on-chain. | `memeperp/oracle/PythLazerProvider.sol`, `memeperp/oracle/lazer/` |
