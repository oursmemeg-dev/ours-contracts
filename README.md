# Ours Contracts — Security-Relevant Source

Smart contracts from [Ours](https://ours.meme) that hold user funds or enforce the rules users rely on, published so anyone can check how each risk is handled.

This is **not** the full protocol. Deployment factories, the sequencer execution engine, keepers, off-chain risk parameters, tests, mocks, deployment scripts and network configuration are not included. The perpetual exchange core is derived from [GMX Synthetics](https://github.com/gmx-io/gmx-synthetics); its unmodified upstream source and audits are public there.

See [SECURITY.md](./SECURITY.md) for a map from each security problem to the contract that solves it.

## Version & Naming

- **Source snapshot:** internal source snapshot `cf8daa2` (BSC Testnet v1, 2026-12-16).
- **Naming note:** This repository uses Ours terminology (`OLP` for single-market LP tokens, `OLV` for project-shared liquidity vaults). Already-deployed testnet contracts may still use upstream names; after mainnet launch, the verified on-chain source is authoritative.

## Layout

| Path | What it covers |
|---|---|
| `contracts/memeperp/meme/` | Meme token, bonding curve, graduation to PancakeSwap and permanent LP lock |
| `contracts/memeperp/vault/` | Creator LP custody with a 7-day withdrawal notice |
| `contracts/memeperp/revenue/` | Fee custody, revenue split, coin-days holder dividends, buyback, platform treasury |
| `contracts/memeperp/mining/` | Loss-mining rewards, vesting, sell/transfer slashing and anti-farming warden |
| `contracts/memeperp/sequencer/` | Trading margin vault and one-click trading session keys (scope and revocation) |
| `contracts/memeperp/fees/` | Risk reserve and Meme referral rebate vault |
| `contracts/memeperp/risk/` | Two-tier emergency pause |
| `contracts/memeperp/oracle/` | Meme TWAP oracle and Pyth Lazer price verification |
| `contracts/memeperp/interfaces/`, `libraries/` | Interfaces and bonding-curve math |
| `contracts/role/`, `contracts/config/`, `contracts/gov/` | Roles and timelocks that bound admin powers |

## Testnet Deployments (BSC Testnet, Chain ID 97 — v1)

Only singleton/implementation contracts included in this repository are listed below. Per-launch / per-project / per-market clones (`MemeToken`, `CurvePool`, `OlpLockVault`, `OlvLockVault`, `LossMining` clones, `RevenueDistributor`) are deployed dynamically per project or market.

| Contract | Path | Address |
|---|---|---|
| `LpLocker` | `contracts/memeperp/meme/LpLocker.sol` | [`0xe32B9D387eA91b63eE57cCb01F3D2eEBd0A1f4C1`](https://testnet.bscscan.com/address/0xe32B9D387eA91b63eE57cCb01F3D2eEBd0A1f4C1) |
| `Migrator` | `contracts/memeperp/meme/Migrator.sol` | [`0x53A0a4b7Bb9F73Bbd4F3386B76479DA99D7eAfA8`](https://testnet.bscscan.com/address/0x53A0a4b7Bb9F73Bbd4F3386B76479DA99D7eAfA8) |
| `ProjectRegistry` | `contracts/memeperp/revenue/ProjectRegistry.sol` | [`0x2d1AB8D8F3bd0923A77ED90127924aD0c932aAEE`](https://testnet.bscscan.com/address/0x2d1AB8D8F3bd0923A77ED90127924aD0c932aAEE) |
| `SettlementRouter` | `contracts/memeperp/revenue/SettlementRouter.sol` | [`0x1EA2a9B0Cf891AD86a43Cd0b441a954CE203569B`](https://testnet.bscscan.com/address/0x1EA2a9B0Cf891AD86a43Cd0b441a954CE203569B) |
| `StrategyRegistry` | `contracts/memeperp/revenue/StrategyRegistry.sol` | [`0x99cA0c5d284af4fD7eed3c9372D1D9A3ac4dB988`](https://testnet.bscscan.com/address/0x99cA0c5d284af4fD7eed3c9372D1D9A3ac4dB988) |
| `FeePool` | `contracts/memeperp/revenue/FeePool.sol` | [`0x81f0D4b5193eda352ABe23ff52696271b6d758D0`](https://testnet.bscscan.com/address/0x81f0D4b5193eda352ABe23ff52696271b6d758D0) |
| `ExecutionGuard` | `contracts/memeperp/revenue/ExecutionGuard.sol` | [`0x1077ADB21925a364bDb5Ea2b7bF367533eAEC9F7`](https://testnet.bscscan.com/address/0x1077ADB21925a364bDb5Ea2b7bF367533eAEC9F7) |
| `UsdPriceSource` | `contracts/memeperp/revenue/UsdPriceSource.sol` | [`0xf473D751bCc661cC050e0581348478dbdbdd10b3`](https://testnet.bscscan.com/address/0xf473D751bCc661cC050e0581348478dbdbdd10b3) |
| `CreatorStrategy` | `contracts/memeperp/revenue/CreatorStrategy.sol` | [`0x0F0350bBC750063A8F25d9C1c7B9441417ADfEFc`](https://testnet.bscscan.com/address/0x0F0350bBC750063A8F25d9C1c7B9441417ADfEFc) |
| `CoinDaysDividend` | `contracts/memeperp/revenue/CoinDaysDividend.sol` | [`0xF8a3Fc140dc2EF308632aaf4a0043b07A3bB0837`](https://testnet.bscscan.com/address/0xF8a3Fc140dc2EF308632aaf4a0043b07A3bB0837) |
| `CappedBuyback` | `contracts/memeperp/revenue/CappedBuyback.sol` | [`0xF3718dDE845D1b18A7b03bcE16F4dB7Ff0bac358`](https://testnet.bscscan.com/address/0xF3718dDE845D1b18A7b03bcE16F4dB7Ff0bac358) |
| `OlpDonationStrategy` | `contracts/memeperp/revenue/OlpDonationStrategy.sol` | [`0xd9a2305d31c86EB043B6108683ca933468281c06`](https://testnet.bscscan.com/address/0xd9a2305d31c86EB043B6108683ca933468281c06) |
| `MerkleDividend` | `contracts/memeperp/revenue/MerkleDividend.sol` | [`0xB26Bf724F73dD98F3A324f2854aC8c04BF4B03CE`](https://testnet.bscscan.com/address/0xB26Bf724F73dD98F3A324f2854aC8c04BF4B03CE) |
| `LossMining` (implementation) | `contracts/memeperp/mining/LossMining.sol` | [`0x4B2de2d8c2E35D74c984802650afF1191795dEa7`](https://testnet.bscscan.com/address/0x4B2de2d8c2E35D74c984802650afF1191795dEa7) |
| `MiningWarden` | `contracts/memeperp/mining/MiningWarden.sol` | [`0x7B8F33DD6101d8cC8338FFe800512Ec6DAF2f32D`](https://testnet.bscscan.com/address/0x7B8F33DD6101d8cC8338FFe800512Ec6DAF2f32D) |
| `SequencerVault` | `contracts/memeperp/sequencer/SequencerVault.sol` | [`0xD58892302ad0CE1189311758577f11Bcb2702876`](https://testnet.bscscan.com/address/0xD58892302ad0CE1189311758577f11Bcb2702876) |
| `TradingSessionRegistry` | `contracts/memeperp/sequencer/TradingSessionRegistry.sol` | [`0x4055CfB81441d31F5dC670fA2DF1733a12EA0C33`](https://testnet.bscscan.com/address/0x4055CfB81441d31F5dC670fA2DF1733a12EA0C33) |
| `RiskReserve` | `contracts/memeperp/fees/RiskReserve.sol` | [`0x3D3fB6864E515dc267aA0e03D45D7D01DED86F95`](https://testnet.bscscan.com/address/0x3D3fB6864E515dc267aA0e03D45D7D01DED86F95) |
| `MemeReferralVault` | `contracts/memeperp/fees/MemeReferralVault.sol` | [`0x8b88235069C24d9d678e599bBdbeAf2B4f9Ca6F2`](https://testnet.bscscan.com/address/0x8b88235069C24d9d678e599bBdbeAf2B4f9Ca6F2) |
| `EmergencyPauser` | `contracts/memeperp/risk/EmergencyPauser.sol` | [`0xF2CD3548703b90e698e56C959996C7218B48C0e0`](https://testnet.bscscan.com/address/0xF2CD3548703b90e698e56C959996C7218B48C0e0) |
| `MemeTwapOracle` | `contracts/memeperp/oracle/MemeTwapOracle.sol` | [`0x4d7A215E3F9ed625989cb8a9fC6Fb4574Fd8D10F`](https://testnet.bscscan.com/address/0x4d7A215E3F9ed625989cb8a9fC6Fb4574Fd8D10F) |
| `PythLazerProvider` | `contracts/memeperp/oracle/PythLazerProvider.sol` | [`0x9e15120dc80D13e1dee2121287eBd6FC08D4E9B7`](https://testnet.bscscan.com/address/0x9e15120dc80D13e1dee2121287eBd6FC08D4E9B7) |
| `PythLazerLib` | `contracts/memeperp/oracle/lazer/PythLazerLib.sol` | [`0x9addf5B9fC1aC72B24a9b8Dc1e0645e0fC8034D4`](https://testnet.bscscan.com/address/0x9addf5B9fC1aC72B24a9b8Dc1e0645e0fC8034D4) |
| `RoleStore` | `contracts/role/RoleStore.sol` | [`0xC559519f77446Ed44a74547ECcf2eA8C48202a85`](https://testnet.bscscan.com/address/0xC559519f77446Ed44a74547ECcf2eA8C48202a85) |
| `ConfigTimelockController` | `contracts/config/ConfigTimelockController.sol` | [`0xdF658C165D915D30C6Fb5f486f5d762D9a85768C`](https://testnet.bscscan.com/address/0xdF658C165D915D30C6Fb5f486f5d762D9a85768C) |
| `TimelockConfig` | `contracts/config/TimelockConfig.sol` | [`0x8311D5dAF276892F370a38A1dE4932F614F94601`](https://testnet.bscscan.com/address/0x8311D5dAF276892F370a38A1dE4932F614F94601) |
| `GovTimelockController` | `contracts/gov/GovTimelockController.sol` | [`0x19B433Ec3DA56D5358679cF2E4CBDcd0ae379949`](https://testnet.bscscan.com/address/0x19B433Ec3DA56D5358679cF2E4CBDcd0ae379949) |

## License

Each file carries its own `SPDX-License-Identifier` header, and that header governs the file.

- `BUSL-1.1` files are derived from GMX Synthetics Contracts, (c) 2022 gmxresearch.eth, under the license in [`LICENSE-GMX-BUSL-1.1`](./LICENSE-GMX-BUSL-1.1). Its Change License is GNU General Public License v2.0 or later.
- `GPL-2.0-or-later` and `MIT` files are distributed under those licenses.
- `contracts/memeperp/oracle/lazer/PythLazerLib.sol` and `PythLazerStructs.sol` are Pyth Lazer library files included unchanged for reference.

## Reporting a vulnerability

Report security issues privately to `oursmemeg@gmail.com` or via [https://ours.meme/help](https://ours.meme/help) instead of opening a public issue.
