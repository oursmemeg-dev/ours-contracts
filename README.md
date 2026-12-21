# Ours Contracts — Security-Relevant Source

Smart contracts from [Ours](https://ours.meme) that hold user funds or enforce the rules users rely on, published so anyone can check how each risk is handled (`68` Solidity source files).

This is **not** the full protocol. Deployment factories, the sequencer execution engine, keepers, off-chain risk parameters, tests, mocks, deployment scripts and network configuration are not included. The perpetual exchange core is derived from [GMX Synthetics](https://github.com/gmx-io/gmx-synthetics); its unmodified upstream source and audits are public there.

See [SECURITY.md](./SECURITY.md) for a map from each security problem to the contract that solves it.

## Version & Naming

- **Protocol version:** **Ours v1** (BNB Smart Chain Testnet, `chainId 97`, snapshot `cce2699`, `2026-12-21`).
- **Naming note:** This repository uses Ours terminology (`OLP` for single-market LP tokens, `OLV` for project-shared liquidity vaults). Already-deployed testnet contracts may still use upstream names; after mainnet launch, the verified on-chain source is authoritative.

## Layout

| Path | What it covers |
|---|---|
| `contracts/memeperp/meme/` | Meme token, bonding curve, graduation to PancakeSwap and permanent LP lock |
| `contracts/memeperp/vault/` | Creator LP custody with a 7-day withdrawal notice |
| `contracts/memeperp/revenue/` | Fee custody, revenue split, TWAP-floored buyback, coin-days holder dividends, platform treasury, and campaign reward vault |
| `contracts/memeperp/mining/` | Loss-mining rewards, vesting, sell/transfer slashing and anti-farming warden |
| `contracts/memeperp/sequencer/` | Trading margin vault and one-click trading session keys (scope and revocation) |
| `contracts/memeperp/fees/` | Risk reserve, Meme referral rebate vault, and on-chain partner channel rebate vault |
| `contracts/memeperp/risk/` | Two-tier emergency pause |
| `contracts/memeperp/oracle/` | Meme TWAP oracle and Pyth Lazer price verification |
| `contracts/memeperp/interfaces/`, `libraries/` | Interfaces and bonding-curve math |
| `contracts/role/`, `contracts/config/`, `contracts/gov/` | Roles and timelocks that bound admin powers |

## Testnet Deployments — Ours v1 (BNB Smart Chain Testnet, `chainId 97`)

Only singleton/implementation contracts included in this repository are listed below. Per-launch / per-project / per-market clones (`MemeToken`, `CurvePool`, `OlpLockVault`, `OlvLockVault`, `LossMining` clones, `RevenueDistributor`) are deployed dynamically per project or market.

| Contract | Path | Address |
|---|---|---|
| `LpLocker` | `contracts/memeperp/meme/LpLocker.sol` | [`0xdBc826f86F24982686Ce35d2379F71559D842F5B`](https://testnet.bscscan.com/address/0xdBc826f86F24982686Ce35d2379F71559D842F5B) |
| `Migrator` | `contracts/memeperp/meme/Migrator.sol` | [`0x37f71d572b140F6494A887acf87568aB8803c41a`](https://testnet.bscscan.com/address/0x37f71d572b140F6494A887acf87568aB8803c41a) |
| `ProjectRegistry` | `contracts/memeperp/revenue/ProjectRegistry.sol` | [`0x4655cc554d88dE815D28B82dC4522D267905BFdE`](https://testnet.bscscan.com/address/0x4655cc554d88dE815D28B82dC4522D267905BFdE) |
| `SettlementRouter` | `contracts/memeperp/revenue/SettlementRouter.sol` | [`0x0bC3a086F41ce871D2510ace9Fd85dd2b2be2BFC`](https://testnet.bscscan.com/address/0x0bC3a086F41ce871D2510ace9Fd85dd2b2be2BFC) |
| `StrategyRegistry` | `contracts/memeperp/revenue/StrategyRegistry.sol` | [`0x5602c2788c7025E15d823426aDDcdD5BaB45b452`](https://testnet.bscscan.com/address/0x5602c2788c7025E15d823426aDDcdD5BaB45b452) |
| `FeePool` | `contracts/memeperp/revenue/FeePool.sol` | [`0x66bC472df220d872Be68393420F1dFCf2Bd432E7`](https://testnet.bscscan.com/address/0x66bC472df220d872Be68393420F1dFCf2Bd432E7) |
| `ExecutionGuard` | `contracts/memeperp/revenue/ExecutionGuard.sol` | [`0x3b85416c0A20f01325770D3e3f4dc3225290cF91`](https://testnet.bscscan.com/address/0x3b85416c0A20f01325770D3e3f4dc3225290cF91) |
| `UsdPriceSource` | `contracts/memeperp/revenue/UsdPriceSource.sol` | [`0x05AD9E1Fce6497C43b7332A0a93fd1f56C0D85BF`](https://testnet.bscscan.com/address/0x05AD9E1Fce6497C43b7332A0a93fd1f56C0D85BF) |
| `CreatorStrategy` | `contracts/memeperp/revenue/CreatorStrategy.sol` | [`0xd93c20aF5cBa102282eF4e21737bE9D5D76f59F9`](https://testnet.bscscan.com/address/0xd93c20aF5cBa102282eF4e21737bE9D5D76f59F9) |
| `CoinDaysDividend` | `contracts/memeperp/revenue/CoinDaysDividend.sol` | [`0x393d97b48f974787b4296047548506b9c4c46d8A`](https://testnet.bscscan.com/address/0x393d97b48f974787b4296047548506b9c4c46d8A) |
| `CappedBuyback` | `contracts/memeperp/revenue/CappedBuyback.sol` | [`0x6A26F4eD2e6BedE9fa4D48f72bbc2Ff7E29ce28D`](https://testnet.bscscan.com/address/0x6A26F4eD2e6BedE9fa4D48f72bbc2Ff7E29ce28D) |
| `OlpDonationStrategy` | `contracts/memeperp/revenue/OlpDonationStrategy.sol` | [`0xf962C2aD90e0bC5d972A48faB8f693c2d9BE7171`](https://testnet.bscscan.com/address/0xf962C2aD90e0bC5d972A48faB8f693c2d9BE7171) |
| `MerkleDividend` | `contracts/memeperp/revenue/MerkleDividend.sol` | [`0x6A2DA21CC0C9b34644Aafd47c1D72E5b54e34fbE`](https://testnet.bscscan.com/address/0x6A2DA21CC0C9b34644Aafd47c1D72E5b54e34fbE) |
| `CampaignRewardVault` | `contracts/memeperp/revenue/campaign/CampaignRewardVault.sol` | [`0x84781F1b77521D0a983f633c07C0cB1159A6276e`](https://testnet.bscscan.com/address/0x84781F1b77521D0a983f633c07C0cB1159A6276e) |
| `LossMining` (implementation) | `contracts/memeperp/mining/LossMining.sol` | [`0xEe2c89Dddb248571eB08026fCbef845f65557AC7`](https://testnet.bscscan.com/address/0xEe2c89Dddb248571eB08026fCbef845f65557AC7) |
| `MiningWarden` | `contracts/memeperp/mining/MiningWarden.sol` | [`0x76e7056219772F75eAD056A1A51249Bc90a93F82`](https://testnet.bscscan.com/address/0x76e7056219772F75eAD056A1A51249Bc90a93F82) |
| `SequencerVault` | `contracts/memeperp/sequencer/SequencerVault.sol` | [`0x918C8908486C57608DB45a733481674Ef4c3dc3E`](https://testnet.bscscan.com/address/0x918C8908486C57608DB45a733481674Ef4c3dc3E) |
| `TradingSessionRegistry` | `contracts/memeperp/sequencer/TradingSessionRegistry.sol` | [`0xFFd779CB26f06271ce66909D50F715836F91451c`](https://testnet.bscscan.com/address/0xFFd779CB26f06271ce66909D50F715836F91451c) |
| `RiskReserve` | `contracts/memeperp/fees/RiskReserve.sol` | [`0xd3fc42649eFdAA153acf4aa5759DC39b42c00d17`](https://testnet.bscscan.com/address/0xd3fc42649eFdAA153acf4aa5759DC39b42c00d17) |
| `MemeReferralVault` | `contracts/memeperp/fees/MemeReferralVault.sol` | [`0x27A3e78f2F06469250BD38329865340a984A903c`](https://testnet.bscscan.com/address/0x27A3e78f2F06469250BD38329865340a984A903c) |
| `ChannelRebateVault` | `contracts/memeperp/fees/ChannelRebateVault.sol` | [`0x86D9c68505677cE8d308fFad9cCC2f544191887a`](https://testnet.bscscan.com/address/0x86D9c68505677cE8d308fFad9cCC2f544191887a) |
| `EmergencyPauser` | `contracts/memeperp/risk/EmergencyPauser.sol` | [`0x8CDCfaa7CF63c783BC53Eb74507E91C91103904e`](https://testnet.bscscan.com/address/0x8CDCfaa7CF63c783BC53Eb74507E91C91103904e) |
| `MemeTwapOracle` | `contracts/memeperp/oracle/MemeTwapOracle.sol` | [`0x8B045dA32020a405a2526b1622FaC13b7a8f2f94`](https://testnet.bscscan.com/address/0x8B045dA32020a405a2526b1622FaC13b7a8f2f94) |
| `PythLazerProvider` | `contracts/memeperp/oracle/PythLazerProvider.sol` | [`0x086Ef672Eb7208450c2d6869C3b7Ba8F05C5c946`](https://testnet.bscscan.com/address/0x086Ef672Eb7208450c2d6869C3b7Ba8F05C5c946) |
| `PythLazerLib` | `contracts/memeperp/oracle/lazer/PythLazerLib.sol` | [`0x6a08CC3837A25AfABD9E164649FF626Cd294fbCB`](https://testnet.bscscan.com/address/0x6a08CC3837A25AfABD9E164649FF626Cd294fbCB) |
| `RoleStore` | `contracts/role/RoleStore.sol` | [`0x80872Df94F203c4de85bBE747A1C7E3C67a44B3B`](https://testnet.bscscan.com/address/0x80872Df94F203c4de85bBE747A1C7E3C67a44B3B) |
| `ConfigTimelockController` | `contracts/config/ConfigTimelockController.sol` | [`0x827759A27304bBe3802CDDc4547b4d4Db17EA291`](https://testnet.bscscan.com/address/0x827759A27304bBe3802CDDc4547b4d4Db17EA291) |
| `TimelockConfig` | `contracts/config/TimelockConfig.sol` | [`0x6898c92F90F687de6396d077679599b18439bfec`](https://testnet.bscscan.com/address/0x6898c92F90F687de6396d077679599b18439bfec) |
| `GovTimelockController` | `contracts/gov/GovTimelockController.sol` | [`0x7b5A64E11524F989A196cdE44Bf3F7403Fe75Eb1`](https://testnet.bscscan.com/address/0x7b5A64E11524F989A196cdE44Bf3F7403Fe75Eb1) |

## License

Each file carries its own `SPDX-License-Identifier` header, and that header governs the file.

- `BUSL-1.1` files are derived from GMX Synthetics Contracts, (c) 2022 gmxresearch.eth, under the license in [`LICENSE-GMX-BUSL-1.1`](./LICENSE-GMX-BUSL-1.1). Its Change License is GNU General Public License v2.0 or later.
- `GPL-2.0-or-later` and `MIT` files are distributed under those licenses.
- `contracts/memeperp/oracle/lazer/PythLazerLib.sol` and `PythLazerStructs.sol` are Pyth Lazer library files included unchanged for reference.

## Reporting a vulnerability

Report security issues privately to `oursmemeg@gmail.com` or via [https://ours.meme/help](https://ours.meme/help) instead of opening a public issue.
