# JetFiPool v3.2 — audit brief

This brief gives the auditor what we know up front: scope, how the system works, the invariants we
believe hold and where they are tested, the limitations we already accept, where we want the most
scrutiny, and what has already been done. The goal is to spend audit time on finding new problems,
not re-deriving known ones. Anything listed as "accepted" may still be challenged. If you think an
accepted risk is worse than we describe, please say so.

This is the authors' description, not an audit report. Nothing here claims the system is safe.

---

## 1. Scope

| Item | Value |
|---|---|
| Repository | https://github.com/jetfi-org/jetfi-contracts |
| Revision | v3.2 with the JF-01…JF-09 fixes (section 8). The repository history was reset to a single commit; identify the source by the SHA-256 below |
| In-scope file | [`contracts/JetFiPool.sol`](contracts/JetFiPool.sol): one contract plus the `IExactToken` interface in the same file |
| SHA-256 of the file | `1086819f1d7acc814d362833fcba345e6577fa38ea0b872caffd596af1137c29` |
| Size | 1,304 lines; **837 nSLOC** (380 comment/NatSpec lines, 88 blank) |
| Inheritance / imports | none. No libraries and no external contracts except the pool token |
| External calls | the pool token only: `balanceOf`, `transfer`, `transferFrom` (through a SafeERC20-style low-level call) |
| Compiler | solc **0.8.39**, `evm_version = cancun`, optimizer on, **200 runs**, **`via_ir = true`** ([`foundry.toml`](foundry.toml)). Needs via-IR, because the 20-field public `positions` getter is stack-too-deep otherwise. Creation code without constructor arguments 20,217 B; runtime 20,537 B after immutables (EIP-170 limit 24,576 B). Deploy gas 4,310,676. |
| Target chain | BNB Smart Chain mainnet (chain ID 56) |
| Pool token | Binance-Peg BSC-USD (USDT), `0x55d398326f99059fF775485246999027B3197955`, 18 decimals. All amounts below are in its wei (1 USDT = 1e18). |
| Reference deployment | **None for this revision.** The BSC testnet pool `0xf18a59d282D84623BBeD3699deE1E939fdf9E9df` runs the **previous** source (SHA-256 `1e04f06d…7aba7`, before JF-01…JF-09), so it is not the audited code (section 7) |

**Out of scope:** the front-end, the off-chain indexer, the bot and the optional keeper. They only
read events or call the permissionless `pokeMany`. Also out of scope: `script/MockUSDT.sol` and
other test tokens, `test/**`, `script/**`, `abi/`, the white papers and the BSC-USD contract itself
(a trust assumption, section 2.10). Scripts are there for convenience; reviewing them is welcome but
not required. Economic exploits of the on-chain rules **are** in scope. Whether the economic
parameters are "good" is not.

The white paper ([`docs/whitepaper-en.md`](docs/whitepaper-en.md)) is the plain-language
specification. If it and the code disagree, the code is authoritative, and we want to know.

---

## 2. System overview

JetFi is an ownerless redistribution pool. There is **no external yield**: payouts come only from
tokens deposited by participants. A deposit buys two separate *claim rights*, both payable only
while the pool has free liquidity:

* **earnings (ROI)** up to a cap of 150% / 120% / 90% of the tranche, by epoch;
* **the body** (the deposit itself), withdrawable after a 30-day lock, with a 15% fee.

Neither the earnings, the body nor the payout schedule is guaranteed or reserved. There is no
owner, admin, pause, proxy, setter, `selfdestruct` or `delegatecall`.

### 2.1 Actors

| Actor | What it can do |
|---|---|
| Participant | `deposit`, `claim`, `reinvest`, `withdrawPrincipal`, `exit` (first 7 days of a cycle), `reinvestReferral`, `withdrawReferral`, perks (`buyAfterburner`, `buyExpress`), `buyPass`. One position per wallet. |
| Upline (referrer) | Gets referral credits on downline fresh deposits (5 levels) and, scaled down, on downline reinvests. Fixed permanently on the downline's first deposit. Must pass `canBeUpline` (active position or any pass) when chosen and `isQualifiedReferrer` at each credit. |
| Pass holder (partner) | Jet Pass tier 1–3 (Pilot / Captain / Commander), permanent per wallet. Always qualified (no position needed), levels 3–5 open, Captain / Commander raise L1 to 8% / 10%. |
| Pass gifter | `buyPassFor(user, tier)` pays for someone else's pass. It only adds rights to `user`. It cannot target `address(0)`, the pool or the token. |
| Fee recipient | Immutable address. Passive: receives `pendingFees` when anyone calls `withdrawFees`. Cannot affect user funds or flows. |
| Anyone | `poke(user)` and `pokeMany(users)` (≤ 100) settle positions that reached their cap and take them out of the rate denominator. This is harmless to the owner. `withdrawFees()` pushes the reserved team fees to the fee recipient. |

### 2.2 Funds flow

The balance splits into two **reserves** and the **free balance**:

```
token.balanceOf(pool) == pendingFees + pendingReferrals + freeBalance()
```

| Action | Token in | Token out | Effect on reserves / free |
|---|---|---|---|
| `deposit(a)` | `a` | – | 5% → `pendingFees`; up to 16% → `pendingReferrals`; the rest is free. Body recorded: `a` (gross). |
| `claim()` | – | 90% of gross | gross ≤ 5% of free (≤ 10% with Express); 5% → `pendingFees`, 5% stays free |
| `reinvest()` | – | – | accrued earnings `x` ≤ free → new tranche `0.9x`; 5% of `x` → `pendingFees`; ≤ 5% of `x` → `pendingReferrals`; the rest of the fee stays free |
| `withdrawPrincipal()` / `withdrawPrincipalChecked(…)` | – | 85% of gross | gross ≤ min(queued body, 5% of free, today's body budget); 5% → `pendingFees`, 10% stays free |
| `exit()` | – | `net` | refund basis − 30% (20% stays free, 10% → `pendingFees`), with an 80%-of-fresh cash cap and a daily budget |
| `withdrawReferral()` | – | 90% | gross leaves `pendingReferrals`; 5% → `pendingFees`, 5% becomes free |
| `reinvestReferral()` | – | – | gross leaves `pendingReferrals` and becomes free; it becomes body and a new tranche |
| `buyPass`, `buyPassFor`, `buyAfterburner`, `buyExpress` | price | – | `price / 2` → `pendingFees`, the rest (incl. the odd wei) free (`_pullSplit`) |
| `withdrawFees()` | – | `pendingFees` | free balance unchanged |
| direct transfer | any | – | free (affects the rate from the next interaction) |

Body and earnings are **not reserved**. Only referral credits and team fees are reserved. Claims,
body withdrawals, exits and reinvest fees spend free balance only, so the reserves are never used
for payouts.

### 2.3 Accounting model

* **Global reward index.** `_rewardIndex` (uint160, scale 1e27 per 100% of principal) grows by
  `cachedRate × Δt × 1e27 / (BPS × 1 day)`. A position earns `principal × (index − indexPaid) / 1e27`,
  bounded by its remaining cap (`baseCap − paid − accrued`). Every state-changing call except
  `withdrawFees` calls `_checkpoint()` first.
* **Adaptive rate, cached.** `dailyRateBps() = 2.5% × min(1, coverage / 50%)`, floor 0.25%, where
  `coverage = freeBalance / totalActivePrincipal`. It is recomputed at the **end** of every
  state-changing call (`_refreshRate`) and stored in `_cachedRate`. The interval until the next call
  accrues at that cached value, so a deposit or donation never raises the rate for time already
  elapsed. It returns 2.5% when nothing earns.
* **Denominator.** `totalActivePrincipal` = the sum of `principal` over positions that are active
  and not `capped`. Queued body has already been cut out of `principal`, so it is not counted. A
  position is flagged `capped` lazily, when it is settled with `paid + accrued ≥ baseCap`.
* **Caps (earnings only).** Each tranche adds `amount × capBps(epoch)` to `baseCap`, with 150% / 120%
  / 90% by epoch. `paid` counts gross claims **and** reinvested earnings, so `paid + accrued ≤ baseCap`.
  Gross cash claims never exceed `cashPayoutCap = baseCap − reinvested`. The body is returned
  outside the cap.
* **Single aggregated position.** A position stores one `principal` (speed), one `baseCap` and one
  `capLeft`, not a list of tranches. `capLeft` is the remaining cap that the current `principal` is
  "sized for". It is used to rescale on top-ups:
  * **Top-up** (fresh deposit or `reinvestReferral`, `_addTranche(rescale = true)`):
    `kept = principal × left / capLeft`, with `left = baseCap − paid − accrued`. Then
    `capLeft = left + cap`, `principal = kept + amount`. Used-up capital stops earning: the old
    principal cannot fill the new tranche's cap, and usage is counted once, not on every top-up. A
    capped position keeps nothing of the old principal (`_uncap`).
  * **Reinvest** (`rescale = false`): the old principal keeps its speed (`principal += net`), but
    `capLeft` is re-sized to `(principal + amount) × (left + cap) / (kept + amount) − cap`, rounded
    up, taking the `min` with the previous value, then `+ cap`. A later top-up then keeps exactly
    what it would have kept before the reinvest, plus the whole new tranche. Within one epoch this
    equals the plain `capLeft + cap`, bit for bit. Across an epoch change, it makes "reinvest → top-up"
    and "top-up → reinvest" give the same principal and cap (section 4, item 3).
  * **Body withdrawal** (`_shrink`): `principal`, the remaining cap and `capLeft` all scale by
    `(earning − matured) / earning`, rounded down. `paid + accrued` stay unchanged. The remaining
    body keeps its speed and its remaining multiple. Reinvested tranches are cut together with the
    body.
* **Epochs** are a pure function of `lifetimeDeposits` = fresh deposits + gross reinvests − exit
  refund bases. They can step back after exits. They only change the cap of **new** tranches.
* **Storage packing.** Hot slot: `_rewardIndex` (uint160) + `_lastCheckpoint` (uint64) +
  `_cachedRate` (uint16) + `epoch` (uint8) + reentrancy flag (uint8). `exitDay`, `expressDay` and
  `bodyDay` share a slot. `Account` = upline + locked + pass + `lastClaimAt` (one slot).

### 2.4 Body: lock with two buckets, proportional withdrawal

Body `B = freshDeposited + refReinvested − principalWithdrawn` (gross; the queue included). It
splits into three buckets (view `bodyBuckets`):

* **locked**: `lockedBody`, while `now < unlockAt`. It earns.
* **matured**: earning body outside the locked bucket. It earns.
* **queued**: `bodyQueued`, taken out of earning by `withdrawPrincipal` and not yet paid.

Lock (`_lock`, on `deposit` and `reinvestReferral`): `lockedBody = (still locked ? lockedBody : 0) + amount`,
`unlockAt = now + 30 days`. A top-up relocks only itself plus the still-locked bucket. Body that
already matured stays matured and withdrawable, so a dust top-up cannot freeze it again. No token
can leave through this path earlier than 30 days after it entered.

`withdrawPrincipal()` and `withdrawPrincipalChecked(minNet, deadline, maxNewQueued, allowZero)`
(JF-02) share one implementation. The plain call is `minNet = 1`, no deadline, any amount queued,
`allowZero = false`. The checked call reverts with `WithdrawalQuoteChanged` and changes nothing if
`block.timestamp > deadline`, if the newly matured body to queue exceeds `maxNewQueued`, if
`net < minNet`, or if `net == 0` without `allowZero`.

1. Cooldown of 24 h, counted only after a call that **paid**.
2. If something matured: settle, `_shrink` the position by `matured / earning`, then
   `bodyQueued += matured` (event `BodyQueued`). The call queues **all** matured body at once.
   The queued body stops earning immediately. The locked bucket keeps earning at the same speed
   and the same remaining multiple. If nothing matured and nothing is queued: `StillLocked`.
3. Pay `gross = min(bodyQueued, 5% of free, bodyBudgetLeft)`. The body budget is 5% of free
   balance, fixed for the UTC day at its first paying call, and shared by all wallets. Claims
   never use it.
4. Fee 15%: 5% → `pendingFees`, 10% stays free; 85% net to the user. A call that only queues
   (budget used up) pays nothing: the plain `withdrawPrincipal()` reverts in that case; only
   `withdrawPrincipalChecked` with `minNet = 0` and `allowZero = true` accepts it. A queue-only call
   does not start the 24 h cooldown. The cycle closes once `B == 0` and `accrued == 0`.

### 2.5 Reinvest

`reinvest()` turns accrued earnings into a new **earning tranche**, not body:

* `amount = min(accrued, (3 × earningBody − principal) / 0.9, freeBalance())`, where
  `earningBody = B − bodyQueued`. Principal counts as 0 when the position is capped. Reverts with
  `NoRoomToReinvest` / `NoLiquidity` / `NoEarnings` when the amount would be 0.
* `paid += amount`, `reinvested += amount`. The net `0.9 × amount` gets a cap of `capBps(epoch)` at
  the current epoch.
* Fee 10% of `amount`: 5% → `pendingFees`, and referral credits at the deposit rates × 31.25%
  (max 16% → 5%), **paid out of the same fee**. The unpaid rest of the fee stays free. Credits are
  bounded by `amount ≤ freeBalance`, so reserves stay backed.
* It counts as turnover: `lifetimeDeposits` (epochs) and the upline's `firstLineVolume` (rank).
* Ceiling: earning principal ≤ 3 × earning body. Without a body, no reinvest is possible.
* Reinvested earnings are not body: `withdrawPrincipal` never returns them. They enter the exit
  refund basis (gross) within the 7-day window.

`compound` and the Double Reinvest perk from v2 are removed.

### 2.6 Early exit

`exit()` works only within 7 days of `openedAt`; the bound `openedAt + 7 days` is inclusive (JF-07). A
cycle opens with `deposit` or `reinvestReferral`. A top-up does not reopen the window. It is
closed if an Afterburner was bought in this cycle.

* `refund = freshDeposited + reinvested − claimed` (gross). Referral reinvested into the position
  is **not** in the basis.
* For `r = refund > 0`: `net = r − floor(r/10) − floor(r/5)` (fees rounded down separately, JF-08),
  capped so that the cycle's net claims plus the exit net ≤ 80% of
  `freshDeposited`. The team gets 10% (or 10/70 of the net when capped); the rest stays in the pool.
* All exits share a budget of 5% of `(freeBalance + exitUsedToday)` per UTC day; above it the call
  reverts with `ExitLimit` (no partial exit).
* It rolls back the **whole refund basis** from `lifetimeDeposits` and from the upline's
  `firstLineVolume`, then deletes the position.

### 2.7 Claims, Express and other perks

* **Claim**: one per wallet per 24 h (`lastClaimAt` is per wallet and survives new cycles). Gross
  ≤ 5% of free; the rest stays in `accrued`. Fee 10%: 5% team, 5% pool.
* **Express**: 2% of `perkBase = max(freshDeposited + refReinvested, principal)`, for 30 days, per
  wallet. With share `s = expressBase / perkBase` (≤ 1): cooldown `24h − 12h × s`, limit
  `5% + 5% × s` of free. The part above 5% comes from a shared daily Express budget of 20% of
  `(free + expressUsedToday)`. A renewal converts the unused time to the new base, so base × time
  is never increased. It can be bought on a capped position, which only speeds up claiming the
  existing `accrued`.
* **Afterburner**: 6% of earning principal → an immediate advance of 5 days at the **current cached**
  rate into `accrued`, bounded by the cap (the price scales down pro rata near the cap). Once per
  14 days. It forfeits exit for the cycle.
* Every perk and pass price is split 50/50 (`_pullSplit`). Perks are not deposits: no referral, no
  epoch progress, no exit refund.

### 2.8 Referral and passes

* Fresh deposits pay 5 levels: 6% / 3% / 1.5% / 1% / 0.5% (12%). Captain / Commander raise L1 to
  8% / 10% (max 16%). Reinvests pay the same levels × 31.25% (max 5%). `reinvestReferral` pays none.
* Level `l` is credited if `referralBps(up, l) > 0` and `isQualifiedReferrer(up)`: a pass holder
  always qualifies. Without a pass, the upline needs an active, not-yet-capped position with earning
  body (queue excluded) ≥ `minRefDeposit` and principal ≥ `minRefDeposit`. Levels 3–5 also need
  a rank: `firstLineVolume ≥ rankVolume`, or any pass. No compression: an unqualified level's share
  stays in the pool.
* `withdrawReferral`: 10% tax (5% team, 5% pool). `reinvestReferral`: the whole balance, tax-free.
  It becomes body (locked 30 days, then 15% on withdrawal) and a tranche at the current epoch. It
  is not fresh money: no credits up the chain, no entry fee, no epoch progress, no first-line
  volume, and no exit refund.
* Tree: `locked` becomes true on the first deposit, or when a pass holder that never deposited is
  first chosen as an upline (it then permanently has no upline). Edges only point to locked
  accounts, so the tree is acyclic. A deposit naming a different upline than the fixed one reverts
  with `UplineAlreadyFixed`.

### 2.9 Position cycle

```
 (none / completed / exited)
        │ deposit | reinvestReferral        → CycleOpened, openedAt = now, per-cycle state reset
        ▼
     ACTIVE, earning ──settle with paid+accrued ≥ baseCap──▶ ACTIVE, capped (out of the denominator)
        ▲   │                                                  │
        │   │ top-up / reinvestReferral / reinvest              │ (body still in it, withdrawable)
        │   └──────── capped → uncapped: only the new tranche earns ◀─┘
        │
        ├── withdrawPrincipal: matured body → queue, position shrinks pro rata (all-matured withdrawal → capped)
        │   └─ body fully paid out and accrued == 0 (last withdrawPrincipal or claim) → COMPLETED
        │
        └── exit() (≤ 7 days after openedAt, no Afterburner in this cycle) → position deleted
```

Per-cycle fields (reset by a new cycle) are the whole `Position`. Per-wallet fields (survive
cycles): upline / locked, pass tier, `lastClaimAt`, `expressUntil`, `expressBase`,
`referralBalance`, `firstLineVolume`.

### 2.10 Trust assumptions

* **No privileged roles, immutable.** Every parameter is a constant or a constructor immutable.
  Nobody can change the rules, pause, upgrade, or move user funds. `feeRecipient` can only receive
  reserved fees. A bug or a wrong constructor value cannot be fixed: it means a new pool and a
  voluntary migration.
* **Token.** BSC-USD is assumed to be a plain ERC-20: exact transfers, no fee on transfer, no
  rebase, no hooks or callbacks, no clawback. Fee-on-transfer on *incoming* transfers is rejected
  by a balance check in `_pull`. Outgoing fees, negative rebases, issuer freezes or a token pause
  cannot be defended against: a pause freezes the pool, and a blocked `feeRecipient` only blocks
  `withdrawFees`. Please confirm the token's actual behaviour on BNB Chain.
* **Timestamps.** The UTC-day, 12 h, 24 h, 7-day, 14-day and 30-day windows use `block.timestamp`.
  We consider a few seconds of validator skew harmless.
* **Front-running** is possible (public mempool); known consequences are in section 4.
* **Off-chain components** (UI, indexer, the optional keeper calling `pokeMany`) are not trusted
  for correctness. The contract must stay safe if they misbehave or disappear.

---

## 3. Invariants and how they are tested

Stateful suites: `RI` = `test/ReviewInvariant.t.sol` (`invariant_accounting`); `RRI` =
`test/ReReviewInvariant.t.sol` (`invariant_ghostsAndFlags`, `invariant_passLicenseAndAcyclicTree`,
plus per-call handler checks reported as violation codes); `LI` = `test/LimitsInvariant.t.sol`
(`invariant_limits` plus per-call handler codes). Each runs 256 runs × 500 calls (128,000 calls,
0 reverts). The handlers call every public action, including `reinvest`, `withdrawPrincipal`,
warps past the lock and across UTC midnight, direct donations, passes and gifts, perks, referral
chains, deposit-exit round trips, and dust and whale sizes. The contract state is compared against
ghost accounting after every call.

| # | Invariant | Checked by |
|---|---|---|
| 1 | `balanceOf(pool) == pendingFees + pendingReferrals + freeBalance()`, and reserves ≤ balance | RI, RRI, LI; `testFuzz_ReservesAlwaysBacked` |
| 2 | `pendingReferrals == Σ referralBalance` | RI, RRI |
| 3 | `totalActivePrincipal == Σ principal` over active, non-capped positions | RI, RRI, LI; `testFuzz_Safe_CompleteKeepsDenominatorExact`, `test_CompleteNeverTouchesDenominator` |
| 4 | `paid + accrued ≤ baseCap`; `capped ⇒ paid + accrued ≥ baseCap` | RI, RRI, LI |
| 5 | Not capped ⇒ remaining cap `baseCap − paid − accrued ≤ capLeft` | RI, RRI, LI; `testFuzz_ReinvestTopUpCommuteAcrossEpochs` |
| 6 | Gross cash claims of a cycle ≤ `cashPayoutCap = baseCap − reinvested`; `claimedNet ≤ claimed` | RI, RRI, LI (per-cycle cash ghost); `test_I1_CashClaimsEqualCashPayoutCapWithReinvest` |
| 7 | Body: `principalWithdrawn ≤ freshDeposited + refReinvested`; `principalOf` equals the ghost "body in − body out"; `locked + matured + queued == principalOf` | RI, RRI, LI |
| 8 | Lock: `unlockAt == last top-up + 30 days`; `lockedBody` and `bodyQueued` equal their ghosts; `lockedBody ≤ earning body` while locked; a matured bucket is never relocked | LI; `test_TopUpWhileLockedJoinsLockedBucket`, `test_TopUpAfterMaturityDoesNotRelockMaturedBody`, `test_DepositLocksBodyFor30Days` |
| 9 | Body withdrawal: gross ≤ 5% of free, ≤ the day's remaining body budget, ≤ queue; one paying call per 24 h; fee exactly 5% + 10%; the budget state equals the ghost and its daily use never exceeds the budget | RI (`bodyBad`), LI; `testFuzz_WithdrawPrincipalFollowsRule`, `test_BodyBudgetSharedAcrossWallets`, `test_ClaimsIgnoreBodyBudget` |
| 10 | Body withdrawal never inflates caps: `baseCap` does not grow, `paid + accrued` unchanged, "remaining cap / earning body" and "principal / earning body" do not grow | `testFuzz_WithdrawNeverInflatesCap`, `test_WithdrawShrinksProRataRestKeepsEarning`, `test_ReinvestIsNotBodyAndShrinksWithIt` |
| 11 | Earning principal ≤ 3 × earning body; no earning body ⇒ principal 0 | RI, RRI, LI; `test_ReinvestCeilingThreeTimesBody` |
| 12 | Reinvest: team gets exactly 5%; referral ≤ 5% < the 10% fee; amount ≤ free balance | RI (`reinvestBad`); `test_ReinvestAddsTrancheFeeReferralTurnover`, `test_ReinvestLimitedByFreeBalance`, `testFuzz_SelfChainReinvestAlwaysNetNegative` |
| 13 | Reinvest and top-up commute when no operation itself crosses an epoch threshold: same `baseCap` and `paid`, principal and `capLeft` within 4 wei, payouts 7 days later within 1e6 wei; after an epoch rollback reinvest-first gains no extra principal or earnings (JF-04) | `testFuzz_ReinvestTopUpCommuteAcrossEpochs` (0/1/2 epoch changes before the operations), `test_ReinvestAndTopUpOrderAfterEpochChange`, `test_ReinvestBeforeTopUpGainsNothing`, `test_JF04_*`, `AcceptanceMath` fuzz (forward / rollback / same epoch / partial withdrawal) |
| 14 | `epoch == f(lifetimeDeposits)`; `lifetimeDeposits` == ghost (fresh + reinvests − exit bases) | RI, RRI |
| 15 | `firstLineVolume[u]` == ghost (fresh + reinvests of direct referrals − their exit bases); never underflows | RRI; `test_ExitAfterReinvestRollsBackTurnover` |
| 16 | A closed cycle (`!active`) holds neither body nor earnings | LI |
| 17 | `cachedDailyRateBps() == dailyRateBps()` after every action (unless a donation happened since); `indexPaid ≤ rewardIndex` | RRI |
| 18 | The rate is never raised retroactively | `test_TimeWeightedRateCannotRiseForPastPeriod` |
| 19 | Exit: `net ≤ 70% × refund`; net claims + exit net ≤ 80% × fresh; exit takes exactly `net + teamFee` from free; exit budget state equals the ghost | RRI, LI codes; `testFuzz_ExitCashOutCappedAt80Percent` |
| 20 | Claim: gross == min(accrued, 5% × free + allowed Express extra) ≤ 10% of free; Express extra within its daily budget; per-wallet cooldown across cycles | LI codes; `test_L01_*` … `test_L03b_*`, `test_Safe_CooldownNotBypassed` |
| 21 | Perks are never paid below what they cover; every perk and pass price is split 50/50 | RI (`perkSplitBad`), RRI (`perkOk`); `testFuzz_PerkSplit`, `test_M1b_ExpressRenewalConservesBaseTimesTime` |
| 22 | `withdrawFees` does not change `freeBalance()` | RRI; `test_FeesArePullBasedAndDoNotChangeFreeBalance` |
| 23 | The referral graph is acyclic; every upline is locked; pass holders are always qualified and valid uplines; an upline is never replaced or silently dropped | RRI `invariant_passLicenseAndAcyclicTree`; `test_ReferralGraphIsAcyclic`, `test_F1_GiftFrontrunNowRevertsInsteadOfSilentDrop` |
| 24 | Queued body earns nothing and gives no referral rights | LI ("qualifies without an earning body"); `test_FullWithdrawalStopsEarningsKeepsAccrued`, `test_WithdrawingPositionLosesReferralRightsPassKeepsThem` |
| 25 | Self-referral round trips lose money: deposit → body through an own chain ≤ 85% + 14.4% = 99.4% (before pass costs); deposit → exit ≤ 94.4%; reinvesting through an own chain is always net negative | `testFuzz_SelfChainRoundTripLoses`, `test_SelfChain30DayRoundTripBound`, `testFuzz_SelfChainReinvestAlwaysNetNegative`, `test_SelfChainCommanderDepositExitIsNetLoss` |
| 26 | Events are enough to rebuild the state (the indexer relies on this) | `testFuzz_EventsRebuildState` |

---

## 4. Known limitations and accepted risks

These are properties of the model that we accept. Most have a test that shows or quantifies them
(test names in brackets).

**Economic model**

1. **No external yield.** Payouts come from other participants' deposits. Early participants
   generally receive more than late ones. Without inflow, payouts decay and eventually stop.
   `maxPayout`, `cashPayoutCap` and `principalOf` are ceilings, not funded obligations.
2. **Body is not reserved and may never come back.** The body is recorded at the **gross** deposit,
   although the 5% entry fee and up to 16% referral credits leave the free balance right away.
   Bodies are not reserved and are not in the rate denominator. With 5% of a shrinking free balance
   per day, a body run decays geometrically: in a fading pool the rest of a body may never be paid.
   The body budget spreads a run out over days; it does not make it whole.
3. **Single aggregated position.** A position stores one `principal`, one `baseCap` and one
   `capLeft`, not a list of tranches. A list would need unbounded gas or a hidden tranche limit;
   merging tranches exactly is not possible in general. Consequences:
   * **A top-up stretches partly used money.** The old principal is cut to
     `principal × remaining / capLeft`. It keeps its remaining entitlement but earns it more slowly,
     over a full new cycle. Example: a top-up at 90% of the cap leaves 10% of the old principal to
     earn the old remaining 10%, about 10× slower. This is deliberate: otherwise "dead" used-up
     principal would fill the new tranche's cap. Usage is counted once, so frequent top-ups do not
     compound the cut [`test_L1_DustTopUpSlowsRemainingEntitlementTenfold`,
     `test_RepeatedTopUpsCountUsageOnce`, `test_ClaimAndRedepositDailyFinishes`].
   * **Order matters only when an operation itself crosses an epoch threshold.** Reinvest and
     top-up commute both within an epoch and after earlier epoch changes, because reinvest re-sizes
     `capLeft` [`testFuzz_ReinvestTopUpCommuteAcrossEpochs`, `test_ReinvestAndTopUpOrderAfterEpochChange`].
     If the deposit or reinvest itself moves `lifetimeDeposits` across a threshold, the later
     tranche legitimately gets the lower cap, so the order changes the result.
     Earlier, during development, a reinvest followed by a top-up across an epoch change charged the
     old tranche's usage to the fresh reinvest tranche as well. That cost the player speed
     (2,094.61 vs 2,116.67 in the regression test) and never favoured the player. The `capLeft`
     re-sizing fixed it. JF-04 then found that after an epoch **rollback** (1 → 0, after exits) the
     re-sizing still gave "reinvest → top-up" a small advantage, because it only handled a falling
     cap; it is now recomputed in both directions with the denominator rounded up
     [`test_JF04_RollbackNoOrderBonus`, `testFuzz_Rollback10`, `testFuzz_Rollback21`]. The fix is in
     the in-scope code, not in the old testnet bytecode.
   * **The reinvest size depends on the body** (3× ceiling). "Reinvest → top-up" and
     "top-up → reinvest" can therefore reinvest different amounts.
4. **Withdrawal is all-or-nothing for the matured body.** One call queues all matured body. A user
   cannot withdraw part and leave the rest earning. Queued body earns nothing while it waits.
5. **No queue priority.** The queue is per position, not global. Every UTC day, the first callers
   get the budget. A call that only queues reserves no place
   [`test_QueueOnlyCallWhenBudgetUsedUp`, `test_BodyBudgetSharedAcrossWallets`].
6. **The rate floor accrues unpaid promises.** At 0.25%/day the pool keeps distributing until free
   balance is spent (≤ 19 wei can remain). After that, `accrued` grows with nothing to pay it
   except new deposits [`test_FloorRateSpendsWholePoolThenAccruesUnpaidPromises`,
   `test_Err_NoLiquidityLeavesAtMost19Wei`, `test_L16_recoveryAfterDrain`].
7. **Accrued debt and queued body are not in the rate.** The rate compares free balance with
   earning principal only. `dailyRateBps()` returns 2.5% when `totalActivePrincipal == 0`, even if
   the pool is empty [`test_PA_DeadPoolReportsFullRate`]. Full rate holds only while free ≥ 50% of
   earning principal [`test_RateThresholdIsFiftyPercentCoverage`].
8. **Reinvest loses in a run.** Reinvested earnings are not body. If the pool weakens, they can only
   come back as claims capped at 5% of free. The UI must say so.
9. **Lazy capping.** A position that reached its cap stays in the denominator until something
   settles it (any action, `poke`, `pokeMany`). Until then it dilutes everyone's rate but never
   over-pays. `pokeMany(100)` ≈ 6.1M gas [`test_PokeManyGasFullBatch`].
10. **Direct token transfers** change the rate only from the next interaction.

**Limits and budgets**

11. **Per-wallet limits are not Sybil-proof.** The 5% claim limit, the 24 h cooldown and the per-call
    body limit are per wallet; splitting across wallets bypasses them. N wallets claiming in one block
    drain free geometrically (×0.95 per claim) [`test_L11_sybilGeometricDrain`]. The exit and body
    budgets are global, so splitting does not raise them [`test_L11b_sybilExitBudgetGlobal`].
12. **First come, first served.** Earlier claimers in a block shrink free balance, so a later claim
    gets less. A front-run claim still burns the victim's cooldown (the remainder stays accrued:
    a delay, not a loss) [`test_L13_claimFrontRunBurnsCooldown`].
13. **UTC-day budgets.** The exit (5%), Express (20%) and body (5%) budgets reset at 00:00 UTC, not
    on a rolling window, so two days of budget can be used one second apart
    [`test_PA_ExitBudgetDoublesAcrossUtcMidnight`, `test_L05_exitBudgetMidnightDouble`,
    `test_L06_expressBudgetMidnightDouble`]. The body budget is fixed at the first paying call of the
    day; the exit and Express budgets are re-measured on every call.
14. **Exit budget griefing.** An exit near the budget can be pushed over it by any claim, or by a small
    deposit + exit. Filling the whole daily budget at 00:00 UTC costs ~2% of free per day
    [`test_PA_ClaimFrontRunTipsExitOverBudget`, `test_L12_griefExitNearBudget`,
    `test_L12b_griefExitBudgetWholeDay`]. No partial exit: a body larger than the budget may never
    exit within the window [`test_WhaleExitDoesNotFitDailyBudgetSmallOneDoes`].
15. **Express weakens anti-whale** by design: up to 10% of free per claim every 12 h, with
    everything above 5% bounded by a shared 20%-of-free daily budget.

**Referral, passes, epochs**

16. **Self-referral is a rebate, not a loss, when combined with earnings.** Through an own chain, a
    deposit brings back up to 16% as referral credits (14.4% after the withdraw tax). Deposit →
    body without earnings returns ≤ 99.4%, and deposit → exit ≤ 94.4%, both before pass costs. With
    earnings on top, the chain acts as an entry rebate. Reinvesting through an own chain is always
    net negative (≤ 5% back on a 10% fee). The 28-wallet ladder in `test/V32Farm.t.sol` (98,529
    USDT, mainnet pass prices, 30 days of daily reinvest, then body and everything else withdrawn)
    ends at −8,830 USDT; the same ladder claiming daily instead of reinvesting ends above an honest
    single position [`test_LadderFarmReinvestIsNetNegative`, `test_SelfReferralWithoutExitIsOnlyAnEntryRebate`].
17. **Reinvest moves epochs and rank without fresh money.** It costs the 10% fee and the reinvesting
    position gets the same lower cap. Exits roll back the whole refund basis
    [`test_ReinvestCountsTowardEpoch`, `test_ExitAfterReinvestRollsBackTurnover`].
18. **Reinvest restores referral qualification** of a capped position without fresh money, if the
    cycle's earning body is ≥ `minRefDeposit` [`test_I_ReinvestRestoresReferralRights`].
19. **Gifted pass + front-run locks the upline.** A third party can gift a pass to a fresh wallet and
    deposit under it; the wallet is then locked *without* an upline. The victim's pending
    `deposit(amount, inviter)` reverts with `UplineAlreadyFixed` instead of silently dropping the
    inviter [`test_F1_GiftFrontrunNowRevertsInsteadOfSilentDrop`]. A pass holder that invites before
    depositing is locked without an upline too.
20. **Dead-address pass sinks.** A pass can be gifted to an address that never acts; credits naming it
    stay reserved forever (no solvency impact) [`test_F2_PassToPoolOrTokenReverts`]. The same holds for
    lost keys.
21. **No compression** of unqualified levels [`test_PA_ReferralCreditsAreNotCompressed`].
22. **Exit forfeits reinvested referral body.** `refReinvested` is not in the exit basis (otherwise
    referral credits could be laundered into exits). A user who reinvests referral and exits within
    7 days loses that part.
23. **No slippage parameters.** A deposit right after another one that crossed an epoch threshold gets
    the next epoch's cap. A deposit crossing a threshold gives the new cap to the whole amount.
    Epochs step back after exits [`test_L2_DepositFrontRunAcrossEpochLowersVictimCap`,
    `test_PA_EpochCrossingDepositTakesNewCapOnWholeAmount`, `test_EpochStepsBackAfterExitsOpenedCapsUnchanged`].
24. **Afterburner redistributes** toward its buyers: its advance competes for the same free balance
    and uses the rate at execution [`test_AfterburnerSelfDisablesInWeakPool`].

**Rounding, casts, immutability**

25. **Rounding dust.** Fees and splits round down (≤ 1 wei per operation). `capLeft` on reinvest
    rounds up and principal on top-up rounds down, so the commutation holds within a few wei
    [`testFuzz_L09_tinyFree`, `testFuzz_L09b_feeRounding`, `test_L09c_dustClaimStillProgresses`].
26. **Narrowing casts** (`uint160` index, `uint16` rate, `uint64` timestamps) are unchecked, but we
    believe them unreachable (the index lasts > 1e22 years at the maximum rate)
    [`test_Safe_IndexHorizonAndHugeDeposit`, `test_PackedSlotViewsAndRange`].
27. **Immutability.** A wrong `feeRecipient` or token cannot be fixed.

---

## 5. Where we want the most scrutiny (priority order)

1. **`_addTranche`, `_shrink`, `capLeft`.** The top-up rescale, the reinvest re-sizing formula
   (rounding up, the `min`, possible underflow of `− cap`), `_uncap`, and the shrink on body
   withdrawal. Can any sequence of deposit / reinvest / withdraw / claim / poke make a position earn
   faster than its tranches allow, regain used cap, earn past `baseCap`, or desync
   `totalActivePrincipal`?
2. **`withdrawPrincipal`.** Bucket arithmetic (`_lockedBody`, `matured = earning − locked`), the
   queue, the cooldown that starts only after paying, the body budget (fixed per day, shared), and
   completion. Any way to take body before 30 days, more than 5% per day per position, more than
   the daily budget, or more than was deposited.
3. **`reinvest`.** The amount limits (3× ceiling, free balance), the referral bound out of the fee,
   turnover accounting, and the interaction with exit (refund basis includes gross reinvests;
   rollback of `lifetimeDeposits` / `firstLineVolume`: can it underflow?).
4. **Reward index and rate.** `_indexNow`, `_checkpoint`, `_settle`, `_newEarnings`, the packed hot
   slot, `indexPaid` on new cycles and after `delete`. Any path that changes free balance or the
   denominator without `_checkpoint` before and `_refreshRate` after.
5. **Claim / Express / exit budgets**, the per-wallet cooldown across cycles, the 80% cash cap.
6. **Referral tree and passes.** Acyclicity, `UplineAlreadyFixed`, `isQualifiedReferrer` with
   queued body, reserve backing of credits (≤ 16% + 5% on deposits, ≤ 5% + 5% on reinvests).
7. **Reentrancy and the token.** `nonReentrant` everywhere, the `_pull` balance-delta check,
   `_tokenCall` return handling, writes after external calls.
8. **Griefing / DoS.** Blocking others' exits, claims or body withdrawals, bloating the denominator,
   `pokeMany` gas, front-running around epoch thresholds and upline selection.

Questions we especially want answered: (a) can the pool ever become insolvent with respect to its
reserves (invariant 1); (b) can anyone receive more cash than the documented bounds, as earnings
or as body; (c) can a third party lower another participant's entitlement, other than through the
accepted races in section 4?

---

## 6. What has already been done

All the reviews below were done by the authors and by AI-assisted reviewers. **There has been no
independent third-party audit.** Suite names such as `Review` / `IndepReview` refer to those
internal rounds.

### 6.1 Tests: `forge test` on this revision: **234 results in 24 suites, all pass**

`forge test --list` shows 235 names; Forge runs the two invariants of `ReReviewInvariant` as one
result, hence 234.

| Suite | Tests | Content |
|---|---|---|
| `JetFiPool.t.sol` | 46 | Core rules, referral / rank / passes, perks, exit strategies, self-chain bounds, reinvest; 2 fuzz |
| `V32.t.sol` | 26 | v3.2: buckets, pro-rata withdrawal, reinvest fee / referral / ceiling / turnover, top-up rescale, reinvest↔top-up commutation across epochs, `withdrawPrincipalChecked` quote protection (JF-02); 3 fuzz |
| `PrincipalLock.t.sol` | 23 | 30-day lock, 15% fee, per-call and daily body budgets, claims vs body budget, 50% coverage threshold, self-chain round trip; 2 fuzz |
| `Limits.t.sol` | 21 | Cooldowns, budgets, UTC midnight, dust, Sybil splitting, griefing costs; 2 fuzz |
| `PreAudit.t.sol` | 18 | Every custom error (all 10 `InvalidConfig` branches), reentrant / false-returning / reverting / no-return tokens, PoCs of documented properties |
| `V22.t.sol` | 16 | `getPosition`, `pokeMany` (incl. a full batch), events, packed slot, per-wallet cooldown; events-rebuild-state fuzz |
| `ReReview.t.sol` | 10 | Perk base coverage, top-up trimming, epoch front-run, 7-day exit bound |
| `PerkSplit.t.sol` | 8 | 50/50 split of every perk; 1 fuzz |
| `IndepReview.t.sol` | 7 | Upline front-run, pass to pool / token, index horizon, cooldown, `pokeMany` junk; 1 fuzz |
| `MainnetParams.t.sol` | 7 | Planned mainnet constructor values (passes 25 / 150 / 1,500, rank 5,000, epochs 250k / 1M) |
| `PassLicense.t.sol` | 7 | Pass as a partner license |
| `Review.t.sol` | 7 | Regressions of the first review |
| `AcceptanceMath.t.sol` | 6 | JF-04 acceptance fuzz: epoch forward 0→1 / 1→2, rollback 1→0 / 2→1, same-epoch rounding, partial withdrawal |
| `AuditArithmetic.t.sol` | 5 | JF-04 order advantage after an epoch rollback, forward-epoch rounding, partial withdrawal with queue and locked body; JF-08 exit residues and both cap branches; 1 fuzz |
| `ReviewInvariant.t.sol` | 5 | `invariant_accounting` + handler self-tests (action coverage, wrong selector / Panic / empty revert must fail) |
| `GasBench.t.sol` | 5 | Gas numbers below |
| `AuditWindow.t.sol` | 3 | JF-07: referral-reinvest-only cycle, exit at exactly 7 days, top-up one second past the window |
| `GuardBranches.t.sol` | 3 | `Reentrant` on re-entry from `transferFrom` and `transfer`; `NoLiquidity` in `reinvest` |
| `ReReviewFix.t.sol` | 3 | Express base fixes |
| `ReReviewInvariant.t.sol` | 3 (2 invariants) | `invariant_ghostsAndFlags`, `invariant_passLicenseAndAcyclicTree`, action coverage |
| `CappedPerks.t.sol` | 2 | Perks and reinvest on a capped position |
| `LimitsInvariant.t.sol` | 2 | `invariant_limits`, action coverage |
| `DeployPreflight.t.sol` | 1 | JF-01: `script/Deploy.s.sol` refuses a wrong chain, token, decimals or any unapproved constructor value |
| `V32Farm.t.sol` | 1 | 28-wallet referral ladder with daily reinvest (section 4, item 16) |

Fuzz: 256 runs per test. Invariants: 256 runs × 500 depth per suite (128,000 calls), with
`fail_on_revert = true` (JF-03): each handler classifies a pool revert as either the expected error
selector of that action or a failure. An unknown selector, an empty revert or a Panic fails the run.

Shell checks outside Forge: `bash test/check-deployment.sh` runs `script/check-deployment.sh`
offline against fixtures (17 scenarios, JF-05 / JF-06); `test/rehearse-local.sh` deploys on a
local Anvil and runs the strict check end to end.

### 6.2 Coverage

`script/coverage.sh` runs `forge coverage --ir-minimum` on a temporary copy where the public
`positions` getter is `internal` (it is stack-too-deep without via-IR). The code is otherwise
unchanged. One test that compares `getPosition` with the getter skips itself there.

| File | Lines | Statements | Branches | Functions |
|---|---|---|---|---|
| `contracts/JetFiPool.sol` | 94.74% (522/551) | 96.05% (730/760) | 99.43% (175/176) | 100% (72/72) |

The 29 uncovered lines are `--ir-minimum` source-mapping artefacts: calls to `_checkpoint()`,
`_refreshRate()` and `_syncEpoch()` at the start of public functions, plus two assignments, all in
functions that are executed. The one uncounted branch is `if (_locked != 1) revert Reentrant();` in
`nonReentrant`: `GuardBranches.t.sol` executes it and asserts the `Reentrant` selector, but under
`--ir-minimum` Forge does not map modifier bodies to source lines.

### 6.3 Slither (0.11.6)

* Without the config, on `contracts/JetFiPool.sol` of this revision: **65 results** (1 High, 26 Medium,
  34 Low, 4 informational), all triaged as not real. The previous revision gave 63; the new results are
  one more `timestamp` and one more `incorrect-equality` signal.
* With [`slither.config.json`](slither.config.json) the previous revision gave **0 results**; that run
  was not repeated on this revision. The reasoning for every excluded detector is in the `_comment`
  of the config. The single High (`reentrancy-balance` in `_pull`) assumes the fixed BSC-USD token:
  no callbacks and no transfer fee (section 2.10). The reasoning
  is in the `_comment` of the config:

| Detector | Count | Why accepted |
|---|---|---|
| `timestamp` | 32 | Mostly non-time comparisons that Slither taints through `block.timestamp`; the real checks are UTC-day / 12 h / 7 d / 30 d windows |
| `incorrect-equality` | 13 | Intentional zero checks on computed values (`price == 0`, `gross == 0`, `totalActivePrincipal == 0`, `amount == 0`) |
| `reentrancy-no-eth` | 8 | Every state-changing function is `nonReentrant`; the writes after the call are `_refreshRate` (must read the post-transfer balance) and pull-then-account |
| `divide-before-multiply` | 5 | < 1 wei of price or fee, in the buyer's favour |
| `reentrancy-benign` | 2 | as above |
| `cyclomatic-complexity` | 2 | `exit` and `withdrawPrincipal`: linear rule sets |
| `reentrancy-balance` | 1 | `_pull` compares the balance before/after on purpose, to reject fee-on-transfer tokens |
| `low-level-calls` | 1 | `_tokenCall`: SafeERC20-style call accepting no-return tokens |
| `costly-loop` | 1 | `pokeMany` writes `totalActivePrincipal` per capped position; bounded by `MAX_POKE_BATCH` (100), ≈ 6.1M gas |

### 6.4 Gas (`forge test --match-contract GasBench --isolate -vv`)

| Call | Gas |
|---|---|
| `deposit` (first, 2-level referral) | 404,532 |
| `deposit` (top-up) | 152,922 |
| `deposit` (top-up after maturity) | 152,852 |
| `claim` (no Express / with Express) | 155,284 / 192,136 |
| `claim` (closes the cycle) | 156,855 |
| `reinvest` (no upline / 1-level referral / again next day) | 144,356 / 186,006 / 168,906 |
| `withdrawPrincipalChecked` (whole body / partial, rest queued) | 215,589 / 159,651 |
| `withdrawPrincipal` (first, whole body) | 214,407 |
| `withdrawPrincipal` (first, partial) | 158,493 |
| `withdrawPrincipal` (next day) | 107,981 |
| `withdrawPrincipal` (matured bucket, rest keeps earning) | 175,370 |
| `exit` | 181,951 |
| `reinvestReferral` | 154,202 |
| `withdrawReferral` | 63,797 |
| `buyPass` | 64,578 |
| `buyAfterburner` | 122,725 |
| `buyExpress` (first / renewal) | 112,803 / 76,049 |
| `poke` (caps a position) | 85,883 |
| `pokeMany` (100 positions capped, in-test) | 6,096,445 |
| `withdrawFees` | 64,300 |

---

## 7. Build, run, deployment

```bash
git clone --recurse-submodules https://github.com/jetfi-org/jetfi-contracts
cd jetfi-contracts
forge build
forge test                                            # 234 results; the invariant suites take several minutes
forge test --match-contract GasBench --isolate -vv    # gas table
script/coverage.sh                                    # coverage
slither .                                             # with slither.config.json
bash test/check-deployment.sh                         # offline scenarios of the deployment check
sha256sum contracts/JetFiPool.sol                     # 1086819f…7c29
```

Foundry 1.x, `forge-std` v1.17.0 (submodule, pinned in `foundry.lock`).

**Previous testnet deployment (BSC testnet, chain 97). Not this revision.**

This pool runs the previous source (SHA-256 `1e04f06d57f934019ba41753ae250262c95fa5a10e83732c4b29e8dd12b7aba7`,
before JF-01…JF-09). It has no `withdrawPrincipalChecked`, and its bytecode does not match a build of
this repository. A testnet pool of this revision has not been deployed yet.

| | |
|---|---|
| Pool | `0xf18a59d282D84623BBeD3699deE1E939fdf9E9df` |
| Deploy block / tx | 147893256 / `0x2330f526b28266d0228f4c168902e914da7da3807a468bd7b23633c2e3880f9e` |
| Verified source | [BscScan](https://testnet.bscscan.com/address/0xf18a59d282D84623BBeD3699deE1E939fdf9E9df#code) · [Sourcify](https://repo.sourcify.dev/97/0xf18a59d282D84623BBeD3699deE1E939fdf9E9df) (`exact_match`) |
| Token | mock USDT `0x0d76E2715eC45f7166f74108B6E7c987f554b5f2` (18 decimals, public mint as a faucet, [`script/MockUSDT.sol`](script/MockUSDT.sol)) |
| Constructor | `script/DeployTestnet.s.sol`: production values except the token. Min deposit 1, min referral deposit 50, epochs 250,000 / 1,000,000, rank 5,000, passes 25 / 150 / 1,500 USDT. Fee recipient = deployer. |

At its own commit (`c7d3604`, previous history) the read-only check against this pool gave PASS 80,
FAIL 0, SKIP 1, with an exact runtime match and Sourcify `exact_match`. Against this revision it
must fail: that is expected and shows the check works.

**Mainnet:** not deployed. `script/Deploy.s.sol` (JF-01) runs only on chain 56 with BSC-USD and
18 decimals, and only when all ten constructor values from `JETFI_*` ([`.env.example`](.env.example))
exactly match the separate approved list `_approved()` in the script. The fee recipient is not
approved yet, so the list is deliberately invalid and the deploy is blocked.
`script/verify.sh` verifies on Sourcify and BscScan. `script/check-deployment.sh` (JF-05 / JF-06) is
a strict release check: exact runtime with metadata, exact creation input with arguments, a
confirmed creation transaction of the right address, Sourcify and BscScan, all read at one pinned
block hash. WARN and SKIP are not allowed; `--diagnostic` (testnet, fork) never prints a release PASS.
Earlier testnet pools (`0xC453b29EC1D5E457a82f882b9CE19D839b874B8d` and others) run older
revisions and are abandoned.

---

## 8. Changes since the previous public revision (`c7d3604`): JF-01…JF-09

The previous public revision (`c7d3604`, SHA-256 `1e04f06d…7aba7`) was reviewed and the findings
JF-01…JF-09 were fixed and re-tested. The repository history was reset to a single commit at this
point. The contract diff is small: one new function, one new error, one arithmetic change and
comments.

| ID | Change | Tests |
|---|---|---|
| JF-01 | `script/Deploy.s.sol` requires chain 56, BSC-USD with 18 decimals and an exact match of all ten constructor values with the separate `_approved()` list. Until the fee recipient is approved the list is invalid on purpose. | `DeployPreflight.t.sol` |
| JF-02 | New `withdrawPrincipalChecked(minNet, deadline, maxNewQueued, allowZero)` and error `WithdrawalQuoteChanged` (section 2.4). The plain `withdrawPrincipal()` now reverts on a zero payout. A queue-only call does not start the 24 h cooldown. `BodyQueued` and `PrincipalWithdrawn.net` tell a queue from a payout. | `V32.t.sol` (`test_CheckedWithdrawalBoundaries`), `PrincipalLock.t.sol` |
| JF-03 | Invariant handlers distinguish success, the expected revert selector of each action and an unexpected revert; unknown, empty and Panic reverts fail the run (`fail_on_revert = true`). Success branches are tested separately. | `*Invariant.t.sol`, `InvariantActions.sol` |
| JF-04 | After an epoch rollback (1 → 0) "reinvest → top-up" gave 30 units of extra principal and 3 USDT of extra earnings over four days. `_addTranche` now recomputes `capLeft` in both directions, rounding the denominator up. In the reproduced case the difference is now −1 wei of principal and 0 earnings. Exact equality under arbitrary rounding is not claimed. | `AuditArithmetic.t.sol`, `AcceptanceMath.t.sol` |
| JF-05 | Strict `script/check-deployment.sh`: exact code with metadata, creation input with arguments, a confirmed creation tx of the right address, Sourcify and BscScan; no WARN or SKIP; diagnostic mode never gives a release PASS. | `test/check-deployment.sh` |
| JF-06 | State and code are read at one canonical block hash (EIP-1898); a block change aborts the check. | `test/check-deployment.sh` |
| JF-07 | A cycle opens with a deposit or a referral reinvest; a top-up does not extend the window; the bound `openedAt + 7 days` is inclusive. Documentation aligned. | `AuditWindow.t.sol` |
| JF-08 | Exit formula documented exactly: `net = r − floor(r/10) − floor(r/5)` for `r > 0`, separate cap `max(0, floor(4 × fresh / 5) − claimedNet)`. Rounding unchanged. | `AuditArithmetic.t.sol` |
| JF-09 | Comments of `afterburnerQuote`, `ReferralCredited` and `CycleOpened` corrected. | — |

Some of the new NatSpec comments in the contract are in Russian; the behaviour is described in
English in this brief and in the white paper.

### Changes of the previous public revision (`ae06491` → `c7d3604`, v2 + perk split → v3.2)

* **Body returns.** The 30-day lock with two buckets, `withdrawPrincipal` (15% fee, 5% per call,
  shared 5% daily budget, pro-rata shrink) and the `lockedBody`, `bodyQueued`, `principalWithdrawn`
  and `unlockAt` fields are new.
* **Caps are earnings-only:** 150 / 120 / 90% (were 250 / 220 / 190% including the body).
* **Full rate up to 50% coverage** (was 10%).
* **`reinvest()`** replaces `compound()`: a new tranche with its own cap, a 10% fee, referral out
  of the fee, the 3× body ceiling, counted as turnover. `bonusCap`, Double Reinvest
  (`buyDoubleReinvest`) and `withdrawing` are removed.
* **Top-up rescale via `capLeft`** (usage counted once), and the reinvest re-sizing of `capLeft`.
* **Exit basis** = fresh + gross reinvests − claimed; the rollback covers the whole basis.
* `Position` has 20 fields. New views: `bodyBuckets`, `reinvestQuote`, `principalQuote`,
  `principalOf`, `bodyBudgetToday`. New events: `Reinvested`, `BodyQueued`, `PrincipalLocked`,
  `PrincipalWithdrawn`.
