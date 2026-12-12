
# JetFi — White Paper

**An ownerless USDT pool on BNB Chain. Daily earnings, with rules written into code for good.**

`JetFiPool` smart contract · BNB Smart Chain

---

## At a glance

JetFi is a shared USDT pool held by a smart contract on BNB Chain. Your deposit starts earning right away: every second, up to 2.5% a day, until earnings on that deposit reach their ROI cap — 150% of the amount in the first epoch. Claim your earnings once a day, or reinvest them into new earning capital with its own limit. The deposit itself is not part of the limit: each amount you put in can be withdrawn after a 30-day lock with a 15% fee, in parts, as far as the pool can pay; the still-locked part keeps earning meanwhile.

The contract has no owner, no admin and no pause button. Rates, limits and fees are constants in open source code; source verification for a new v3.2 deployment must be checked separately on the block explorer. Nobody, including the team, can change the rules or move anyone's funds.

| | |
|---|---|
| Asset | USDT (BEP20) on BNB Chain |
| Rate | up to 2.5% a day, adaptive, never below 0.25% |
| ROI cap (earnings) | 150% / 120% / 90% of the deposit, by epoch |
| Deposit withdrawal | after a 30-day lock on each amount, 85% back, up to 5% of the free balance per call, once a day; all withdrawals together up to 5% a day |
| Claims | once every 24 hours, 10% fee |
| Reinvest | new earning capital with its own ROI cap; 10% fee (5% to the team, up to 5% to your inviters); capital up to 3× the deposit |
| Referral program | 5 levels: 6 / 3 / 1.5 / 1 / 0.5% (up to 16% with Jet Pass) |
| Early exit | within the first 7 days, 70% back |
| Minimum deposit | 1 USDT |
| Governance | none: no owner, no admin functions, no upgrades |

---

## 1. Vision

DeFi promised finance without middlemen, yet most yield products still run on trust in a team: someone holds a key that can change the rate, halt withdrawals or take the deposits. Users are the last to find out.

JetFi takes the opposite approach. It is a mutual redistribution pool with no privileged address at all. Every rule — how much accrues, how much you can claim, what the fees are and where they go — is written into the contract once and enforced automatically. You can read it, check it and run the numbers before you deposit a single dollar.

Earnings are paid from the pool's shared balance, which is funded by participants' deposits. There are no external strategies, no lending and no native token, so every risk is in plain sight: they are described in section 10, and everything that happens to the money is visible on-chain. The model rests on three principles:

1. **Transparency.** Every action is a public transaction. The pool balance, the current rate and your position are read straight from the contract.
2. **Self-regulation.** The rate follows the pool balance, and limits keep any single participant from draining the pool. Instead of collapsing, the pool slows down smoothly and speeds up again as new deposits arrive.
3. **Fairness to those who stay.** A fifth of every early exit, half of the fee on every claim and two thirds of the fee on every deposit withdrawal stay in the pool and work for all participants.

---

## 2. How the pool works

### 2.1. Deposit and position

Connect a wallet, approve USDT and deposit from 1 USDT. Each wallet has one position, and new deposits are added to it.

Your full deposit earns. The 5% entry fee and the referral bonuses paid to your inviters do not reduce your position: a 100 USDT deposit earns on 100 USDT.

### 2.2. Adaptive rate

The pool has one rate for everyone. It depends on **coverage**: the pool's free balance relative to earning capital.

- **Free balance** is all the USDT in the pool minus reserves: unclaimed referral balances and team fees. Payouts come only from the free balance.
- **Earning capital** is the total of deposits that are currently earning. Positions that have reached their limit and deposits that are being withdrawn are not counted.

The rule:

- while the free balance is at least 50% of earning capital, the rate is at its maximum of **2.5% a day**;
- below that, the rate scales with coverage: `rate = 2.5% × coverage / 50%`;
- the minimum rate is **0.25% a day**.

| Earning capital | Free balance | Coverage | Daily rate |
|---|---|---|---|
| 1,000,000 USDT | 600,000 USDT | 60% | 2.5% |
| 1,000,000 USDT | 500,000 USDT | 50% | 2.5% |
| 1,000,000 USDT | 250,000 USDT | 25% | 1.25% |
| 1,000,000 USDT | 50,000 USDT or less | 5% or less | 0.25% |

The rate is recalculated after every action in the pool. New deposits raise coverage and bring the full rate back; payouts and deposit withdrawals lower it. The full-rate threshold is high (50%): the rate starts to fall earlier, while the pool still holds money to return deposits. That is why outflows don't break the pool: it slows down and keeps distributing what it holds, then speeds up again when new participants join.

### 2.3. Earnings

Earnings accrue every second at the current rate and build up on your position until you claim or reinvest them. At 2.5% a day, a 100 USDT deposit earns 2.5 USDT a day.

### 2.4. ROI cap

Each deposit and each reinvest comes with an ROI cap: the most the position can receive in earnings for it. The deposit itself is not inside the limit: it comes back separately, after the lock (section 2.5). The limit depends on the epoch in which you deposit or reinvest:

| Epoch | ROI cap | Earnings, net | With the deposit withdrawal (85%) |
|---|---|---|---|
| 1 | 150% of the deposit | ×1.35 | ×2.20 |
| 2 | 120% of the deposit | ×1.08 | ×1.93 |
| 3 | 90% of the deposit | ×0.81 | ×1.66 |

"Net" means after the 10% claim fee and the 15% deposit withdrawal fee. The limit is locked in when you deposit and never grows afterwards: a new epoch does not affect deposits already made, and a deposit withdrawal shrinks the remaining limit in proportion to the part withdrawn. Once earnings reach the limit, the position stops accruing and leaves earning capital, which frees up the rate for everyone else. The deposit stays in the position until you withdraw it.

The ROI cap is a ceiling, not a commitment by the pool: how much is paid, and how fast, depends on the pool balance.

### 2.5. Deposit withdrawal

Your principal is this cycle's deposits plus the referral balance you reinvested in this cycle. Reinvested earnings are not part of it.

- **30-day lock, two parts.** Your principal has a locked part and an unlocked part. A top-up or referral-balance reinvest joins the locked part together with any principal that hasn't unlocked yet, and that part's 30 days start again; principal that has already unlocked stays available. A top-up on day 29 moves the old amount too, a top-up on day 31 doesn't. The app shows both parts and the unlock date (in the contract: `bodyBuckets`, the position's `unlockAt` and `lockedBody`, and `principalQuote`).
- **One request for the whole unlocked part.** The first withdrawal after an unlock queues the whole unlocked part at once. It stops earning, and earning capital (reinvested earnings included) and the remaining ROI cap shrink by the same share: if half of the earning principal unlocks, half the capital and half the remaining limit are left. The locked part keeps earning at the same pace; a withdrawal only ever lowers the limit.
- **15% fee:** 5% goes to the team, 10% stays in the pool. You receive 85%.
- **In parts.** One deposit withdrawal takes at most **5% of the pool's free balance**, at most once every 24 hours per position. A large deposit comes out over several days. Deposit withdrawals have their own timer and their own 5%, separate from claims. Express doesn't apply to them.
- **Shared daily budget.** All deposit withdrawals together take at most **5% of the free balance per UTC day**. The amount is fixed at the first deposit withdrawal of the day: deposits that arrive later that day don't raise it. A withdrawal pays the smallest of your queue, 5% of the current free balance and what is left of the budget: when the budget is nearly used up, the payout is partial. If the payout is zero, `withdrawPrincipal()` reverts without changing the queue. Only `withdrawPrincipalChecked` can queue the unlocked amount without a payout, with your explicit consent (`allowZero = true` and `minNet = 0`). If the daily budget is exhausted, try again after 00:00 UTC. This budget is separate from the early-exit budget. Claims neither use it nor wait for it: in a rush of withdrawals, only deposit returns are spread out, and earnings payouts stay as they are. `bodyBudgetToday` shows what is left today.
- **Accrued earnings stay yours** and are claimed as usual. You can top up at any time, including while your queue is being paid out. If the whole principal is queued, the position stops earning and leaves earning capital.
- **End of the cycle.** The cycle closes once the principal is fully withdrawn and no earnings are left.

> **Example.** A 50,000 USDT deposit and a pool free balance of 400,000 USDT. One withdrawal takes up to 20,000 USDT of the deposit (17,000 USDT net); that is also the whole daily budget. If the balance holds and nobody withdraws a deposit before you on those days, the whole deposit is out in about 3 days.

Deposits are not reserved: they are a promise, not money set aside. Deposit withdrawals, like claims, are paid only from the free balance. If there is no free balance, the rest of the deposit waits, like unpaid earnings. In a rush of withdrawals the daily budget is shared first come, first served, and getting the whole deposit out can take days, sometimes weeks. In a fading pool, 5% of a shrinking balance each day means ever smaller amounts, and a deposit may never come out in full.

**When to withdraw.** Withdrawing unlocked principal shrinks earnings and the remaining limit by the same share, so the most cash comes from earning up to the limit and then withdrawing the deposit: in epoch 1 at the maximum rate, that is 135 USDT of earnings by day 60 plus 85 USDT of deposit — 220 USDT for every 100. Withdrawing right after the lock, on day 30, gives 67.5 + 85 = 152.5 USDT and stops earnings. Reinvesting for 30 days and withdrawing the deposit on day 30 gives only 85 USDT: the reinvest goes away with the deposit. Every path depends on the pool being able to pay.

The only way to take the deposit out before 30 days is early exit in the first 7 days of a cycle (section 6).

### 2.6. Epochs

The epoch is set by the pool's net deposits — all deposits and earnings reinvests minus the amounts returned by early exits:

| Epoch | Pool net deposits | Limit for new deposits and reinvests |
|---|---|---|
| 1 | below 250,000 USDT | 150% |
| 2 | from 250,000 USDT | 120% |
| 3 | from 1,000,000 USDT | 90% |

Epochs change only the limit for new deposits. The rate is the same in every epoch — up to 2.5% a day — so early participants keep their speed as the pool grows.

The epoch always matches current net deposits. If early exits bring the total back below a threshold, the epoch steps back. This protects participants from manipulation: nobody can push the pool into the next epoch with a large deposit and exit straight away, lowering limits for everyone. A deposit withdrawal after the lock doesn't move the epoch back: it is completed participation, not a cancellation.

### 2.7. Claims and the claim limit

Claim your earnings with the Claim button once every 24 hours (counted from this wallet's previous claim, including one in a previous cycle: a new cycle doesn't let you claim sooner). The claim fee is 10%: 5% stays in the pool and 5% goes to the team. You receive 90%.

A single claim can take at most **5% of the pool's free balance**. Regular claims go through in full: with a free balance of 200,000 USDT, one claim can be up to 10,000 USDT. If you have earned more, the rest is not lost — it stays on your position and can be claimed over the following days. This keeps a large holder from emptying the pool in one transaction. The limit is based on the free balance at the moment of your claim: if others claim just before you, your payout can be slightly lower, and the rest likewise stays accrued.

If the free balance is zero, claims pause; your earnings are kept and become claimable as new deposits come in.

### 2.8. Reinvest

Reinvest turns all your earnings into new earning capital in one transaction: a separate part of the position with its own ROI cap at the current epoch.

- **10% fee on the amount:** 5% goes to the team, up to 5% to your inviters at their referral levels × 31.25% (1.875% at level 1, 2.5% with Captain, 3.125% with Commander; 0.9375 / 0.46875 / 0.3125 / 0.15625% at levels 2–5). Whatever isn't paid out stays in the pool. The other 90% becomes earning capital.
- **Its own limit:** 150% / 120% / 90% of the amount that became capital. A 10 USDT reinvest in epoch 1 means 9 USDT of capital and +13.5 USDT of limit. The reinvested earnings themselves count as already received from the old limit.
- **Ceiling:** the position's earning capital is at most 3× its earning principal. A single reinvest is at most the pool's free balance (the fee is reserved out of it).
- **Not principal:** a reinvest is not locked and is not returned by a deposit withdrawal. When you withdraw principal, it shrinks by the same share as the earning principal.
- **Volume:** a reinvest moves the pool's epochs and counts towards your inviter's first-line volume, like a deposit.

Reinvesting through your own referral chain always loses money: even with Commander at every level, the chain gets back exactly 5% of the amount, while the fee is 10%.

Reinvesting pays off only while the pool keeps paying at a high rate for a long time: your money stays in the pool longer and the income comes later (see the example in section 2.11). In a model built on real inflows, where the pool weakens over time, participants who reinvested got back less on average than those who claimed every day. Reinvesting also raises the early-exit refund base (section 6).

### 2.9. Top-ups

You can add to your position at any time, including while your principal is being withdrawn. A new deposit gets its own limit at the current epoch, earns referral bonuses for your inviters and pays the entry fee, just like the first one. A top-up is locked for 30 days together with the part of your principal that is still locked (section 2.5).

One detail matters: the part of your earlier deposit that has already used up its limit stops earning. If the position has received half its limit, after a top-up half of the old amount keeps working, plus the new deposit. In effect, every part of your deposit moves towards its own limit at the normal pace.

> **Example.** A 100 USDT deposit has received 75 of its 150 USDT limit. You top up 100 USDT. Earning capital: 50 (the remaining half of the old deposit) + 100 = 150 USDT. Remaining limit: 75 + 150 = 225 USDT. At 2.5% the position earns 3.75 USDT a day and reaches its limit in 60 days. The position's principal is 200 USDT: if the old 100 USDT had already unlocked before the top-up, it stays unlocked; otherwise both amounts unlock 30 days after the top-up.

A top-up does not extend the early-exit window (section 6). A top-up into a position that has already reached its limit locks only the new amount (plus any still-locked part); only the new amount earns.

### 2.10. Cycles

A cycle starts when you open a position with a deposit (`deposit`) or by reinvesting your referral balance (`reinvestReferral`). A position is completed once its principal is fully withdrawn and no earnings are left, or after an early exit. Reaching the ROI cap doesn't close the cycle: the deposit stays in the position until it is withdrawn. While the deposit is being withdrawn, you can still top up within the same cycle.

| Carries over between cycles | Starts fresh |
|---|---|
| Your inviter | ROI cap, earning capital and the deposit lock |
| Jet Pass | Early-exit window |
| Remaining Express time | Afterburner cooldown |
| First-line volume (rank) | |
| Referral balance | |
| Time since your last claim (the 24-hour countdown) | |

### 2.11. Example: a 100 USDT deposit

Calculated at the maximum rate of 2.5% a day throughout, in epoch 1, claiming once a day; the deposit is withdrawn after earnings have reached the limit.

| | Claim only | Reinvest for 30 days, then claim | Reinvest up to the 3× ceiling, then claim |
|---|---|---|---|
| Earnings on day 1 | 2.5 USDT | 2.5 USDT | 2.5 USDT |
| Earning capital after reinvesting | 100 USDT | ≈ 195 USDT (day 30) | 300 USDT (≈ day 49) |
| Earnings received | 135 USDT | ≈ 168 USDT | ≈ 205 USDT |
| Deposit withdrawal received | 85 USDT | 85 USDT | 85 USDT |
| Total received | 220 USDT | ≈ 253 USDT | ≈ 290 USDT |
| Position completed | ≈ day 60 | ≈ day 69 | ≈ day 80 |

Every day brings 2.5 USDT of earnings, or 2.25 USDT net of the claim fee. By day 30 you have received 67.5 USDT of earnings, and from that day the deposit can be withdrawn (85 USDT net): if the pool pays, you are in profit from day 30. Claims alone cover the deposit by about day 45. Reinvesting gives more in total, but later: all that time the money stays in the pool and depends on its balance.

At a lower rate, timelines stretch proportionally: at 1.25% a day, the limit takes about 120 days.

---

## 3. Referral program

JetFi rewards invitations across five levels. Bonuses are paid on your referrals' fresh deposits — the first one and every top-up — and never reduce their deposit: your referral earns on the full amount, and the bonus comes out of the share that would otherwise go to the pool.

### 3.1. Levels

| Level | Who | Bonus | Requirement |
|---|---|---|---|
| 1 | people you invite directly | 6% (8% with Captain, 10% with Commander) | active position or Jet Pass |
| 2 | people they invite | 3% | active position or Jet Pass |
| 3 | third level | 1.5% | rank or Jet Pass |
| 4 | fourth level | 1% | rank or Jet Pass |
| 5 | fifth level | 0.5% | rank or Jet Pass |
| | **Total** | **12% (up to 16%)** | |

Earnings reinvests by your referrals also pay a bonus, at 31.25% of the level rate, out of the reinvest fee (section 2.8). Referral-balance reinvests and pass and perk purchases pay no bonuses.

### 3.2. Rank

Levels 3–5 unlock with **rank**: once your first-line volume — the total deposits and earnings reinvests of the people you invited directly — reaches 5,000 USDT. The contract tracks rank on its own, with no applications or manual reviews. Volume builds up over time and carries over between your cycles. If a referral exits early, the amount refunded to them is subtracted from your volume.

The other way to unlock levels 3–5 straight away is any Jet Pass (section 4).

### 3.3. When bonuses are paid

Your inviter is set with your first deposit and never changes. Any wallet with an active position or any Jet Pass can be an inviter. If your first deposit is made without one, you can't add one later. A pass holder who has never deposited is left without an inviter of their own as soon as the first person joins through their link.

**With any Jet Pass**, a bonus is always paid at every level the pass opens: with or without your own position, while your position is earning or after it has reached its limit, and regardless of the 50 USDT minimum. The pass works as a partner license (section 4).

**Without a pass**, a bonus on a given deposit is paid if, at the moment of that deposit, you have:

- an active position;
- earning principal in the current cycle (deposits plus reinvested referral balance, excluding anything withdrawn or queued for withdrawal) of at least 50 USDT, and earning capital of at least 50 USDT;
- a position that hasn't reached its ROI cap yet.

If a condition isn't met, that level's bonus is not paid and stays in the pool, and the chain moves on to the next level. So without a pass, keep your position active: once it reaches its limit, a top-up of 50 USDT or more, or an earnings reinvest, gets your bonuses flowing again. A deposit withdrawal that leaves less than 50 USDT of earning principal ends bonuses without a pass immediately; with a Jet Pass they keep coming.

### 3.4. Referral balance

Bonuses build up on your referral balance. You can:

- **withdraw** it at any time — 10% tax (5% stays in the pool, 5% to the team);
- **reinvest** it into your position tax-free — the whole balance at once, from 1 USDT. The amount starts earning and gets a limit at the current epoch, just like a top-up. If you have no position, reinvesting opens a new one.

A reinvested referral balance becomes part of your principal: it is locked for 30 days like a top-up (together with any still-locked principal), and after the lock it comes back through a deposit withdrawal with a 15% fee, more than a direct balance withdrawal (10%). But it is not new money: it pays no bonuses to your inviters and no entry fee, doesn't move the epoch or first-line volume, and isn't refunded by an early exit. It does count towards bonus eligibility: together with your own deposits in the cycle it must reach 50 USDT (section 3.3).

### 3.5. Example

You hold a 500 USDT position. You invite 5 friends, each depositing 200 USDT. They invite 10 more people at 100 USDT each, who in turn bring in deposits of 2,000 USDT.

| Level | Deposits | Rate | Bonus |
|---|---|---|---|
| 1 | 1,000 USDT | 6% | 60 USDT |
| 2 | 1,000 USDT | 3% | 30 USDT |
| 3 | 2,000 USDT | 1.5% | 30 USDT with rank or Jet Pass, otherwise 0 |
| | | **Total** | **90–120 USDT** |

You can withdraw the 120 USDT (108 USDT net) or reinvest it tax-free: in epoch 1, that adds up to 180 USDT of ROI cap, and after the 30-day lock the 120 USDT itself comes back as principal (102 USDT net).

---

## 4. Jet Pass

Jet Pass is a permanent wallet status for people who build teams, and a partner license. You buy it once; it works in every cycle and never expires.

| Pass | Price | What it gives |
|---|---|---|
| Pilot | 25 USDT | Levels 3–5 straight away, no rank needed |
| Captain | 150 USDT | Levels 3–5 + 8% on level 1 instead of 6% |
| Commander | 1,500 USDT | Levels 3–5 + 10% on level 1 instead of 6% |

- An upgrade costs the price difference: Pilot to Captain is 125 USDT, Captain to Commander is 1,350 USDT.
- Half of every pass price stays in the pool and works for all participants; half goes to the team.
- A pass is a partner license: bonuses are paid at every level it opens, even without your own position, after your position has reached its limit or started a deposit withdrawal, and regardless of the 50 USDT minimum (section 3.3). Your link works right after the purchase, no deposit needed.
- A pass can be gifted: you can buy or upgrade one for another wallet. Same prices and split, the buyer pays, and the pass stays with the recipient forever. A gift only adds rights to the recipient and changes nothing in their position.

**When it pays off** (in bonuses, before the withdrawal tax):

| Pass | Pays off once |
|---|---|
| Pilot | deposits on levels 3–5 reach 833 USDT |
| Captain (upgrade from Pilot) | first-line deposits reach 6,250 USDT |
| Commander (upgrade from Captain) | first-line deposits reach 67,500 USDT |

Pilot suits you if your team grows deep before your first line reaches the volume for rank. Captain and Commander are for leaders with a large first line. A partner who invites people without a deposit of their own needs any pass to earn bonuses at all.

---

## 5. Perks

Perks are paid boosts for your position. Their price is split like a Jet Pass: 50% stays in the pool and strengthens the balance for everyone, 50% goes to the team. Perks speed up how fast you get your earnings; they don't raise the total your position pays out to your wallet and don't apply to the deposit withdrawal.

**Perk base.** Express is priced as a percentage of the perk base: the capital in your position this cycle. That is the cycle's deposits plus any reinvested referral balance, or your earning capital if it is larger (which happens after an earnings reinvest). For a fresh 100 USDT deposit, the perk base is 100 USDT. Express covers exactly the base you paid for. The app shows your current base.

### 5.1. Afterburner

Credits 5 days of earnings upfront at the current rate.

- **Price:** 6% of the position's earning capital.
- **Advance:** 5 days of earnings at the current rate. At 2.5% a day, that's 12.5% of your capital.
- **Cooldown:** 14 days.
- The advance counts towards your ROI cap, so the position reaches its limit 5 days sooner. Close to the limit, both the advance and the price scale down proportionally.
- The advance is claimed under the normal rules: once every 24 hours, up to 5% of the free balance.
- Buying it closes early exit for the current cycle.
- Unavailable if the whole principal is queued for withdrawal: the position no longer earns.

> **Example.** A 100 USDT position at 2.5%: you pay 6 USDT and immediately get 12.5 USDT of earnings (11.25 USDT net).

**When it pays off.** The advance is larger than the price as long as the rate is above 1.2% a day. Afterburner is for those who want their earnings sooner, while the pool runs at a high rate. At a low rate the advance is small and the perk loses its point.

### 5.2. Express

Claims twice a day, with double the claim limit.

- **Price:** 2% of the perk base for 30 days.
- Claim every 12 hours instead of 24, up to 10% of the free balance per claim instead of 5%.
- **Express covers the base you paid for.** If your position grows afterwards — a top-up, a referral-balance reinvest, an earnings reinvest, or a new cycle with a larger deposit — Express applies in proportion to the paid share of the base: the claim interval is `24 h − 12 h × share` and the claim limit is `5% + 5% × share`. With half the base paid, you can claim every 18 hours, up to 7.5% of the free balance.
- **Renewing** costs 2% of the current perk base and gives 30 days on the whole base. Unused time from the previous Express is converted to the new base: remaining time × old base ÷ new base. If the base hasn't changed, renewing simply adds 30 days.
- Whatever Express claims take above the regular 5% comes from a shared budget: at most 20% of the free balance per UTC day across all Express holders. Once that budget is used up, claims still go through at the regular size of up to 5%.
- Express is tied to your wallet and carries over into a new cycle; the paid share is then measured against the new cycle's base.
- Express does not close early exit.
- Express speeds up earnings claims only, including while your principal is being withdrawn. It doesn't apply to the deposit withdrawal itself: that is always once every 24 hours and up to 5%.

> **Example.** The pool has 400,000 USDT of earning capital and a 40,000 USDT free balance, so coverage is 10% and the rate is 0.5%. Your 100,000 USDT position accrues about 500 USDT a day. Without Express the 2,000 USDT per-claim limit already covers daily accrual. Express costs 2,000 USDT for 30 days and allows claims every 12 hours up to 4,000 USDT each; it does not raise the rate.
>
> Ten days later you top up another 100,000 USDT. Your perk base is now 200,000 USDT and half of it is paid for: you can claim every 18 hours, up to 7.5% of the free balance instead of 10%. Renewing for 4,000 USDT (2% of 200,000) restores the full boost: 30 days plus the remaining 20 days × ½, so 40 days in total.

**When it pays off.** Express is built for large positions: when a day's earnings exceed 5% of the free balance, or a backlog has built up. For a small position, it only adds a second claim each day. Buy it after your top-ups, not before, so that it covers your whole position.

### 5.3. Comparison

| Perk | Price | Duration | What it speeds up | Early exit |
|---|---|---|---|---|
| Afterburner | 6% of earning capital | every 14 days | earnings: +5 days at once | closes it |
| Express | 2% of the perk base | 30 days, per wallet | claims: every 12 h, up to 10% (on the paid base) | stays open |

---

## 6. Early exit

**A week to change your mind.** Within 7 days of opening your position, you can close it and get your deposit back, minus a 30% fee.

**How much you get back:**

1. Refund base = the cycle's deposits + earnings reinvested (the full amount, fee included) − everything already claimed (before the claim fee).
2. 30% fee: 20% stays in the pool, 10% goes to the team. You receive 70% of the base.
3. Everything the position pays to your wallet in a cycle that ends in early exit (claims + refund) is capped at 80% of the cycle's deposits.

| Situation | Base | Received at exit | Total received in the cycle |
|---|---|---|---|
| 100 USDT deposit, nothing claimed | 100 | 70 USDT | 70 USDT |
| Claimed 15 USDT (13.5 net) | 85 | 59.5 USDT | 73 USDT |
| Reinvested 15 USDT | 115 | 80 USDT (80% cap) | 80 USDT |

Reinvested earnings count toward the refund base; a reinvested referral balance does not. The reinvest fee is not refunded. Unclaimed earnings are not paid out, and the position closes.

Early exit is the only way to take your deposit out before the 30-day lock ends. After the window, the deposit comes back only through a deposit withdrawal (section 2.5). The two paths are never open at the same time: the exit window lasts exactly 7 days from the start of the cycle, and the deposit lock ends on day 30 at the earliest.

**Rules:**

- A cycle starts when you open a position with a deposit (`deposit`) or by reinvesting your referral balance (`reinvestReferral`). The window runs from the moment the cycle opens (`openedAt`) through the instant exactly 7 days later, inclusive. Top-ups neither restart nor extend it.
- Early exit is unavailable if you bought Afterburner in this cycle.
- Referral-balance reinvests and payments for Jet Pass and perks are not refunded.
- All exits together can take at most **5% of the pool's free balance per UTC day**, first come, first served. The budget is shared and shrinks when others exit or claim before you. An exit goes through in full or not at all: if your refund doesn't fit in what's left of the budget (especially if it would take most of it), try again right after 00:00 UTC or once the pool has grown.

The exit window is there to let you change your mind, not as an emergency exit at the end of the road. The short window and the daily budget protect those who stay: a wave of exits can't drain the pool all at once.

---

## 7. Fees and where they go

| Action | Fee | To the pool | To the team |
|---|---|---|---|
| Deposit | 5% | — | 5% |
| Claim | 10% | 5% | 5% |
| Earnings reinvest | 10% | the unpaid part of the referral share | 5% (and up to 5% to inviters) |
| Referral balance withdrawal | 10% | 5% | 5% |
| Referral balance reinvest | 0% | — | — |
| Deposit withdrawal | 15% | 10% | 5% |
| Early exit | 30% | 20% | 10% |
| Jet Pass | pass price | 50% | 50% |
| Afterburner, Express | perk price | 50% | 50% |
| Network fee | gas in BNB | — | — (to network validators) |

When the 80% early-exit cap applies, the team receives 1/7 of the amount paid out and the rest stays in the pool.

**Where a 100 USDT deposit goes:** 5 USDT is the entry fee; up to 12 USDT (up to 16 USDT with Commander) goes to referral bonuses for your inviters, if you have any and they meet the conditions; the remaining 79–95 USDT adds to the pool's free balance. Your position still earns on the full 100 USDT.

Everything that stays in the pool adds to the free balance and supports the rate for all participants. Team fees and referral balances are held in the contract as a separate reserve: payouts never touch them, and the team can't take more than the fees it has earned. Fees go to one address only, set at deployment.

---

## 8. Security and trust

JetFi is designed so that the only thing you need to trust is the code.

**What nobody can do, including the team:**

- change the rate, limits, fees or any other rule;
- pause the pool or block claims or wallets;
- withdraw participants' deposits or the referral reserve;
- upgrade or replace the contract code.

**Why:**

- **No owner.** The contract has no admin functions, no proxy, no upgrade mechanism and no pause. Parameters are set once at deployment and are immutable from then on.
- **Open source; deployment verification required.** Check that the source of the new v3.2 pool is matched against its deployed bytecode on BscScan before using it. Anyone can read the rules and check live values: the rate, the free balance, the epoch, their own position.
- **Reserves are always backed.** Referral balances and team fees (including the team's share of deposit withdrawal fees) are reserved inside the contract. Claims and deposit withdrawals are paid only from the free balance and never touch those reserves. Deposits and ROI caps themselves are not reserved: they are ceilings, not funded liabilities.
- **Deposit withdrawals only by the rules.** `withdrawPrincipal` never pays a deposit out before its unlock time, takes at most 5% of the free balance per call and at most once every 24 hours per position, and all deposit withdrawals together take at most 5% of the free balance per UTC day. The queued part stops earning immediately; any still-locked part keeps earning and remains in earning capital. `principalOf` and `principalQuote` show the remaining principal and when the next withdrawal is possible.
- **Fees only by the rules.** Team fees are sent to one immutable address. Anyone can trigger the transfer, but the funds can only go to that address and only up to the fees earned.
- **Protection against common attacks.** Re-entering the contract is blocked on every action. The contract only accepts a token that transfers exactly the stated amount. The app asks for an approval of exactly your deposit amount, never an unlimited one.
- **Tested.** The code is covered by automated tests, including thousands of randomised scenarios that check its key properties: reserves stay backed, payouts never exceed limits, early exit can't return more than 80% of a deposit, and a deposit can't be withdrawn before its lock ends, more than 5% of the free balance at a time or beyond the shared daily budget.
- **Works without the website.** Every function is available directly on BscScan: even if the site is down, you can claim your earnings and withdraw your deposit from the Write Contract tab.


**Addresses:**

| | |
|---|---|
| Pool contract | `[at launch]` — view on BscScan |
| USDT (BEP20) | `0x55d398326f99059fF775485246999027B3197955` |
| Team fee recipient | `[at launch]` |
| Source code | https://github.com/jetfi-org/jetfi-contracts |

A step-by-step guide to checking the contract is in the user guide, under “Security and verification”.

---

## 9. Roadmap

| Stage | Status |
|---|---|
| Smart contract: five-level referral program, rank, Jet Pass, perks | Done |
| Automated tests and economic modelling | Done |
| Web app: deposit, dashboard, calculator, referrals, activity feed, 14 languages | Done |
| BNB Chain testnet | Done |
| White paper and documentation | Done |
| Independent code audit | Planned |
| BNB Chain mainnet launch, code verification on BscScan | Next |
| Event indexer and public pool statistics | Done |
| Documentation in 12 more languages | Next |
| DefiLlama listing, community leader program | Next |

---

## 10. Risks

Like any DeFi protocol, JetFi involves risk. Assess it for yourself before depositing.

- **Smart contract.** The code is open, tested and cannot be changed, but software bugs can never be ruled out entirely. Immutability also means they cannot be fixed after launch.
- **Payouts depend on the pool balance.** The pool has no external income: earnings and deposit withdrawals are paid from participants' deposits. If new deposits slow down, the rate falls, payouts slow down and a position may not reach its limit. The full rate holds only while the free balance is at least 50% of earning capital, so it drops earlier. People who join later may receive less than they put in. Early exit is limited by its window and the daily budget.
- **Getting your deposit back is not guaranteed.** Deposits are not reserved. After unlocks, many participants can withdraw at once. All deposit withdrawals together take at most 5% of the free balance a day, so in a rush getting your deposit out stretches over days or weeks: whoever comes first in the day gets paid. In a fading pool, the rest of a deposit may never come out. Every top-up is locked for 30 days together with the still-locked part of the principal. The unlocked part is queued in full and stops earning from that moment, even if the payout takes a while.
- **Token and network.** The pool runs on USDT on BNB Chain. Actions by the token issuer (such as freezing funds) and network outages are outside the pool's control. Network fees are paid in BNB, whose price moves.
- **No promise of returns.** The rate and limits are maximums, not a promise of payouts. Past results and models do not predict future ones. Only deposit what you can afford to lose, and check the rules in your country.

---

## Appendix. Parameters

| Parameter | Value |
|---|---|
| Network | BNB Smart Chain (chain ID 56) |
| Token | USDT BEP20, `0x55d398326f99059fF775485246999027B3197955` |
| Minimum deposit | 1 USDT |
| Entry fee | 5% (to the team) |
| Rate | up to 2.5% a day; full at 50% coverage or more; minimum 0.25% |
| ROI cap (earnings only) | 150% / 120% / 90% (epochs 1 / 2 / 3); with the deposit withdrawal, up to ×2.20 / ×1.93 / ×1.66 net |
| Deposit withdrawal | this cycle's deposits + referral balance reinvested this cycle; 30-day lock; a top-up is locked together with the still-locked part, unlocked principal stays available; 15% fee (10% to the pool, 5% to the team); up to 5% of the free balance per call, once every 24 hours per position; all withdrawals together up to 5% of the free balance per UTC day; a request queues the whole unlocked part and the position shrinks pro rata |
| Epoch 2 / 3 starts at | 250,000 / 1,000,000 USDT of net deposits and reinvests |
| Claims | once every 24 hours per wallet (a new cycle doesn't reset the countdown), up to 5% of the free balance; 10% fee (5% to the pool, 5% to the team) |
| Reinvest | new earning capital with its own limit at the current epoch; 10% fee (5% to the team, up to 5% to inviters: level rates × 31.25%); capital at most 3× the earning principal; not principal: not locked, shrinks pro rata on deposit withdrawal; counts towards epochs and first-line volume |
| Referral levels | 6 / 3 / 1.5 / 1 / 0.5%; level 1 is 8% with Captain, 10% with Commander |
| Referral bonus conditions | any Jet Pass; without a pass: active position, own cycle deposits plus referral-balance reinvest and earning capital of at least 50 USDT, limit not reached (principal queued for withdrawal doesn't count) |
| Rank (levels 3–5) | first-line volume of 5,000 USDT or any Jet Pass |
| Referral balance withdrawal | 10% tax (5% to the pool, 5% to the team); reinvest tax-free, becomes principal (30-day lock) |
| Jet Pass | Pilot 25 / Captain 150 / Commander 1,500 USDT; 50% to the pool, 50% to the team; partner license; can be gifted to another wallet |
| Afterburner | 6% of earning capital → 5 days of earnings at once; every 14 days; 50% to the pool, 50% to the team |
| Perk base | cycle deposits + referral balance reinvested this cycle, or earning capital if larger |
| Express | 2% of the perk base for 30 days; claims every 12 h, up to 10% (pro rata to the paid share of the base); shared budget of 20% a day; 50% to the pool, 50% to the team |
| Early exit | 7 days from opening the position (the only way to take the deposit out before 30 days); 70% of the base, total capped at 80% of deposits; 30% fee (20% to the pool, 10% to the team); budget of 5% of the free balance per UTC day |
| Governance | no owner, admin functions, proxy or pause |
