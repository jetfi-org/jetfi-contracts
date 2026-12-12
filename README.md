# JetFi — smart contract (v3.2)

JetFi is an ownerless USDT pool on BNB Chain. One immutable contract, [`contracts/JetFiPool.sol`](contracts/JetFiPool.sol): no owner, no admin keys, no upgrade proxy, no pause. After deployment nobody, the team included, can change the rules or move participants' funds.

- Website: https://jetfi.org · App: https://app.jetfi.org · Docs: https://jetfi.org/docs
- White paper: [English](docs/whitepaper-en.md) · [Русский](docs/whitepaper-ru.md)
- Audit brief: [AUDIT.md](AUDIT.md)
- Telegram: [@JetFiNews](https://t.me/JetFiNews) · [@JetFiChat](https://t.me/JetFiChat) · [@JetFiApp](https://t.me/JetFiApp)

> **Risk.** Payouts come from the pool itself, i.e. from other participants' deposits. Neither earnings nor the return of your deposit is guaranteed or reserved. The daily rate falls when the pool is thin, deposit withdrawals can take days or never complete in a fading pool, and late participants can lose money. Only deposit what you can afford to lose.

## Deployments

| Network | Address | Verified source |
|---|---|---|
| BNB Smart Chain (56) | at launch | — |
| BSC Testnet (97), this revision | not deployed yet | — |
| BSC Testnet (97), previous v3.2 revision | `0xf18a59d282D84623BBeD3699deE1E939fdf9E9df` (block 147893256), source SHA-256 `1e04f06d…7aba7`, **before** the JF-01…JF-09 fixes | [BscScan](https://testnet.bscscan.com/address/0xf18a59d282D84623BBeD3699deE1E939fdf9E9df#code) · [Sourcify](https://repo.sourcify.dev/97/0xf18a59d282D84623BBeD3699deE1E939fdf9E9df) (exact match to the previous source) |

Earlier testnet pools (e.g. `0xC453b29EC1D5E457a82f882b9CE19D839b874B8d`) run older revisions and are abandoned.

Compiler: solc 0.8.39, `evm_version = cancun`, optimizer 200 runs, `via_ir = true` (see [`foundry.toml`](foundry.toml)). The bytecode of a deployment of this revision can be reproduced from this repository and checked with `script/check-deployment.sh`. The testnet pool above runs the previous source, so it does **not** match this build.

## Rules in one table

All values are constants or constructor parameters, immutable after deployment.

| Rule | Value | In code |
|---|---|---|
| Daily rate | 2.5% while the free balance covers ≥ 50% of earning capital; below that it scales down proportionally, floor 0.25% | `BASE_DAILY_RATE_BPS`, `FULL_RATE_COVERAGE_BPS`, `MIN_DAILY_RATE_BPS` |
| Earnings cap | 150% / 120% / 90% of each tranche by epoch (epochs by total net deposits and reinvests); **earnings only**, the deposit comes back separately | `EPOCH0/1/2_CAP_BPS` |
| Entry fee | 5% to the team | `ENTRY_FEE_BPS` |
| Claim | 10% fee (5% stays in the pool, 5% to the team); one claim ≤ 5% of the free balance, once per 24 h per wallet | `CLAIM_*`, `MAX_CLAIM_SHARE_BPS` |
| Deposit lock and withdrawal | Each deposit is locked for 30 days. A top-up is locked together with the still-locked part; the part that already unlocked stays withdrawable. A withdrawal queues the whole unlocked part: it stops earning, and the position shrinks pro rata while the locked part keeps earning. `withdrawPrincipalChecked` adds quote protection (minimum net, deadline, maximum newly queued amount); a zero payout reverts unless explicitly allowed. 15% fee (10% stays in the pool, 5% to the team). Up to 5% of the free balance per call, once per 24 h, and all withdrawals together share 5% of the free balance per UTC day. | `withdrawPrincipal`, `withdrawPrincipalChecked`, `PRINCIPAL_*`, `BODY_DAILY_BPS` |
| Reinvest | Accrued earnings become a new earning tranche with its own cap (not deposit). 10% fee: 5% to the team, up to 5% to referrers out of the same fee. Earning capital ≤ 3× the deposit. Counts toward epochs and referral rank. | `reinvest`, `REINVEST_*`, `MAX_REINVEST_MULTIPLE` |
| Early exit | Within 7 days of opening (inclusive): deposits + reinvests − claims, 30% fee, ≤ 80% cash back in total, shared daily exit budget | `exit`, `EXIT_*` |
| Referral | 5 levels on deposits: 6% / 3% / 1.5% / 1% / 0.5%; Jet Pass Captain/Commander raise L1 to 8% / 10%; levels 3–5 need a rank or any pass; on reinvests the same levels × 31.25% (≤ 5%) | `REF_*`, `REINVEST_REF_SCALE_BPS` |
| Jet Pass | Pilot / Captain / Commander (constructor prices); a partner license; price 50% to the pool, 50% to the team | `buyPass`, `buyPassFor` |
| Perks | Afterburner (5-day advance, 6%), Express (faster, larger claims, 2%); price 50% to the pool, 50% to the team | `buyAfterburner`, `buyExpress` |

The white paper explains all of this in full, with examples: [English](docs/whitepaper-en.md), [Русский](docs/whitepaper-ru.md).

## Check it yourself

1. Once the pool is deployed, open its verified source on BscScan and compare it with [`contracts/JetFiPool.sol`](contracts/JetFiPool.sol) (`sha256sum`: `1086819f1d7acc814d362833fcba345e6577fa38ea0b872caffd596af1137c29`).
2. Search the source: there is no `onlyOwner`, `Ownable`, `pause`, upgrade proxy, `selfdestruct` or `delegatecall`.
3. Read the immutable parameters on BscScan → *Read Contract*: `token`, `feeRecipient`, `minDeposit`, pass prices.
4. Run the tests below, or the read-only post-deployment check: `script/check-deployment.sh <pool-address>` (exact runtime and creation code, constructor values against the approved list in `script/Deploy.s.sol`, Sourcify and BscScan; `--diagnostic` for testnet or a fork).

## Build and test

Requires [Foundry](https://book.getfoundry.sh/).

```bash
git clone --recurse-submodules https://github.com/jetfi-org/jetfi-contracts
cd jetfi-contracts
forge build
forge test            # 234 results in 24 suites: unit, fuzz and invariant
```

The suite covers the rules above with fuzzing and stateful invariants. These include: the accounting always matches the token balance, reserves are always backed, the deposit is never overdrawn and its lock holds, a deposit withdrawal never inflates payout limits, earning capital stays ≤ 3× the deposit, reinvest and top-up commute, and there are no referral cycles. It also covers the findings of earlier internal review rounds (`test/Review*`, `test/ReReview*`, `test/IndepReview*`, `test/Limits*`) and the JF-01…JF-09 retest (`test/Audit*`, `test/AcceptanceMath.t.sol`, `test/DeployPreflight.t.sol`, `test/GuardBranches.t.sol`). Offline checks of the deployment scripts: `bash test/check-deployment.sh`, and a full local rehearsal on Anvil: `test/rehearse-local.sh`. Coverage: `script/coverage.sh`. Static analysis: `slither .` with [`slither.config.json`](slither.config.json); the excluded detectors are justified there. Numbers are in [AUDIT.md](AUDIT.md).

## Deploy

`script/Deploy.s.sol` runs only on BNB Chain mainnet (56) with BSC-USD, and only when the constructor parameters from the environment (see [`.env.example`](.env.example)) exactly match the approved list `_approved()` in the script. Until the fee recipient is approved, that list is deliberately invalid and the deploy is blocked. `script/DeployLocal.s.sol` deploys to a local Anvil. `script/DeployTestnet.s.sol` deploys the testnet pool with a mock USDT. `script/verify.sh` verifies on Sourcify and BscScan. `script/check-deployment.sh` checks the parameters, bytecode and verification of a live deployment.

## Security

An independent audit is planned; the report link will be added here. The audit brief, with scope, invariants and known limitations, is [AUDIT.md](AUDIT.md). Please report vulnerabilities privately via a GitHub security advisory on this repository.

## License

MIT — see [LICENSE](LICENSE).
