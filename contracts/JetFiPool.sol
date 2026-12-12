// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/// @notice Minimal ERC-20 surface used by the pool. The pool token must be a plain ERC-20:
///         no fee on transfer (rejected on deposit by a balance check), no rebase, no transfer
///         hooks, no clawback. Return values are optional (see JetFiPool._tokenCall). Deployment
///         target: Binance-Peg BSC-USD (USDT, 18 decimals) on BNB Chain; all amounts are in its wei.
interface IExactToken {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @title JetFi redistribution pool
/// @notice Immutable redistribution pool, NOT an investment vault or a principal guarantee.
/// @dev No external yield exists. ROI caps and the principal (body) are limits, not funded
///      liabilities. Users may receive less than deposited, or nothing, if free liquidity is exhausted.
///      v3: the body is locked for PRINCIPAL_LOCK, then withdrawable with a 15% fee, at most 5% of free
///      liquidity per call and per day, all bodies together within a daily budget of 5% of free
///      liquidity (claims never touch it); earnings (ROI) are separate from the body, capped at
///      150/120/90% by epoch. v3.2: two body buckets (a top-up relocks only itself and the still-locked
///      body, matured body stays withdrawable); withdrawing the matured body shrinks the position pro
///      rata and the rest keeps earning; reinvest() turns earnings into a new earning tranche (not body)
///      with its own ROI cap, a 10% fee (5% team + up to 5% referral) and a ceiling of 3x the body.
///      Accounting identity: token.balanceOf(this) == pendingFees + pendingReferrals + freeBalance().
///      Must be compiled with via-IR (the 20-field `positions` getter is stack-too-deep otherwise);
///      tools that build without it (coverage, Slither) can read positions through getPosition.
contract JetFiPool {
    /// @notice Constructor argument out of range (see the constructor checks).
    error InvalidConfig();
    /// @notice A state-changing function was re-entered (e.g. from a token callback).
    error Reentrant();
    /// @notice Deposit or referral reinvest below minDeposit.
    error BelowMinimum();
    /// @notice Upline is the caller itself, or has neither an active position nor a Jet Pass.
    error BadReferrer();
    /// @notice The caller (or the poked user) has no active position.
    error Inactive();
    /// @notice Nothing accrued to claim.
    error NoEarnings();
    /// @notice Earning principal already reached MAX_REINVEST_MULTIPLE x the earning body.
    error NoRoomToReinvest();
    /// @notice Referral balance is zero.
    error NoReferralBalance();
    /// @notice No team fees pending.
    error NoFees();
    /// @notice Claim cooldown (24h, or shorter with express) has not passed.
    error ClaimCooldown();
    /// @notice Exit would pay nothing: no fresh basis left or the 80% cash cap is used up.
    error NothingToExit();
    /// @notice Exit outflow does not fit today's shared exit budget (5% of free liquidity).
    error ExitLimit();
    /// @notice More than EXIT_WINDOW since the position (cycle) was opened.
    error ExitWindowClosed();
    /// @notice The whole earning body is in the locked bucket (until positions(user).unlockAt) and
    ///         nothing is queued.
    error StillLocked();
    /// @notice Less than PRINCIPAL_WITHDRAW_COOLDOWN since the last body withdrawal of this position.
    error WithdrawCooldown();
    /// @notice No body left to withdraw (only accrued earnings remain: claim them).
    error NothingToWithdraw();
    /// @notice Today's shared body budget (BODY_DAILY_BPS of free liquidity) is used up and the call
    ///         had nothing new to queue; the queued body is payable from the next UTC day. Claims never
    ///         use this budget.
    error BodyBudgetExhausted();
    /// @notice Котировка устарела, сумма ниже согласованной или в очередь попадёт больше согласованного.
    error WithdrawalQuoteChanged();
    /// @notice 5% of free liquidity rounds to zero (free balance below 20 wei), or (reinvest) the free
    ///         balance is zero, so the reinvest fee cannot be reserved.
    error NoLiquidity();
    /// @notice Token call reverted or returned false.
    error TokenTransferFailed();
    /// @notice The pool received a different amount than requested (fee-on-transfer token).
    error UnsupportedToken();
    /// @notice Pass tier is unknown or not above the current one.
    error BadPassTier();
    /// @notice Perk price rounds to zero. Afterburner: the position is capped or at its cap
    ///         (nothing left to advance), or its principal is wei-sized. Express does not need an
    ///         earning position: only a wei-sized perk base gives a zero price, and it stays
    ///         purchasable on a capped position (see buyExpress).
    error NotEarning();
    /// @notice Afterburner bought less than AFTERBURNER_COOLDOWN ago in this cycle.
    error PerkCooldown();
    /// @notice Afterburner was bought in this cycle: exit is closed.
    error ExitForfeited();
    /// @notice pokeMany got more than MAX_POKE_BATCH addresses.
    error BatchTooLarge();
    /// @notice buyPassFor for address(0).
    error ZeroAddress();
    /// @notice deposit() named an upline but the account's upline is already fixed (possibly to none).
    error UplineAlreadyFixed();
    /// @notice buyPassFor() to the pool or the token: they can never use referral credits.
    error BadPassRecipient();

    uint256 public constant BPS = 10_000;
    uint256 private constant INDEX_SCALE = 1e27;
    uint256 private constant DAY = 1 days;
    uint256 public constant ENTRY_FEE_BPS = 500;    // 5% of fresh deposits to team
    uint256 public constant CLAIM_FEE_BPS = 500;    // 5% of gross claim to team
    uint256 public constant CLAIM_POOL_BPS = 500;   // 5% of gross claim stays in pool
    /// @notice Referral: 5 levels of fresh deposits (never on referral reinvest),
    ///         6% / 3% / 1.5% / 1% / 0.5% = 12%; reinvest() pays the same levels scaled by
    ///         REINVEST_REF_SCALE_BPS out of its own fee. Levels 1-2 pay any qualified referrer;
    ///         levels 3-5 need a rank (first-line volume >= rankVolume) or any Jet Pass.
    ///         A Captain pass lifts L1 to 8%, a Commander pass to 10% (max total 16%).
    ///         A Jet Pass is a partner license: its holder qualifies without a position
    ///         (see isQualifiedReferrer) and can be chosen as an upline (canBeUpline).
    uint256 public constant REF_LEVELS = 5;
    uint256 public constant REF_L1_BPS = 600;
    uint256 public constant REF_L2_BPS = 300;
    uint256 public constant REF_L3_BPS = 150;
    uint256 public constant REF_L4_BPS = 100;
    uint256 public constant REF_L5_BPS = 50;
    uint256 public constant REF_L1_CAPTAIN_BPS = 800;
    uint256 public constant REF_L1_COMMANDER_BPS = 1000;
    uint256 public constant REF_WITHDRAW_TAX_BPS = 1000; // 5% to team, 5% to pool
    uint256 public constant REF_WITHDRAW_TEAM_BPS = 500;  // team part of REF_WITHDRAW_TAX_BPS
    /// @notice Jet Pass tiers, permanent per wallet. Price is paid in the pool token,
    ///         50% stays in the pool's free balance, 50% to the team reserve (see _pullSplit).
    uint8 public constant PASS_NONE = 0;
    uint8 public constant PASS_PILOT = 1;     // levels 3-5 open without the volume rank
    uint8 public constant PASS_CAPTAIN = 2;   // + L1 8%
    uint8 public constant PASS_COMMANDER = 3; // + L1 10%
    /// @notice v3.2 reinvest(): accrued earnings become a new earning tranche (NOT body: never withdrawn
    ///         by withdrawPrincipal, never refunded beyond the exit rules) with its own ROI cap at the
    ///         current epoch. Fee 10% of the reinvested amount: 5% to the team, up to 5% to qualified
    ///         uplines (referral rates x REINVEST_REF_SCALE_BPS: 16% max -> 5%), the unpaid rest stays in
    ///         the pool. The referral on a reinvest is always below the fee, so reinvesting through an own
    ///         referral chain always loses at least the 5% team part. Counts as turnover like a deposit:
    ///         lifetimeDeposits (epochs) and the upline's firstLineVolume.
    uint256 public constant REINVEST_FEE_BPS = 1000;
    uint256 public constant REINVEST_TEAM_BPS = 500;
    uint256 public constant REINVEST_REF_SCALE_BPS = 3125; // 16% x 31.25% = 5% = fee - team part
    /// @notice Earning principal stays <= 3 x the earning body (body not queued for withdrawal):
    ///         bounds compounding growth (and its weight in the rate denominator) per unit of real money.
    uint256 public constant MAX_REINVEST_MULTIPLE = 3;
    /// @notice Gross ROI cap of a new tranche by epoch (see capBps), NOT funded. v3: earnings only,
    ///         the body comes back separately (withdrawPrincipal), so body + ROI = the former 250/220/190%.
    uint256 public constant EPOCH0_CAP_BPS = 15_000; // 150%
    uint256 public constant EPOCH1_CAP_BPS = 12_000; // 120%
    uint256 public constant EPOCH2_CAP_BPS = 9_000;  // 90%
    /// @notice Daily rate ceiling 2.5%, the same in every epoch (NOT guaranteed). Epochs only
    ///         lower the payout cap of NEW deposits, so early entrants keep full speed.
    uint256 public constant BASE_DAILY_RATE_BPS = 250;
    /// @notice Full base rate while free liquidity covers >= 50% of earning principal,
    ///         then the rate falls linearly with coverage down to the floor (v3: was 10%).
    uint256 public constant FULL_RATE_COVERAGE_BPS = 5000;
    /// @notice Rate floor 0.25%/day: the pool keeps distributing until it is fully spent
    ///         (no dust stuck by bps rounding). Trade-off: once free liquidity is gone,
    ///         earnings keep accruing as unpaid promises, payable only from new deposits.
    uint256 public constant MIN_DAILY_RATE_BPS = 25;
    /// @notice Anti-whale: one claim takes at most 5% of free liquidity, once per day per
    ///         wallet. Small claims are paid in full; a large backlog is paid out gradually.
    ///         Splitting a deposit across wallets bypasses it: this is a fairness rule, not Sybil-proof.
    uint256 public constant MAX_CLAIM_SHARE_BPS = 500;
    uint256 public constant CLAIM_COOLDOWN = 1 days;
    /// @notice Early exit of the body: 30% fee — 20% stays in the pool, 10% to the team.
    uint256 public constant EXIT_POOL_FEE_BPS = 2000;
    uint256 public constant EXIT_TEAM_FEE_BPS = 1000;
    /// @notice Early exit never pays more than 80% of the cycle's fresh deposits in cash, counting
    ///         net claims already received this cycle. Stops reinvest-to-cap + claims + exit (and a
    ///         self-referral rebate on top) from returning the whole body within the exit window.
    uint256 public constant EXIT_TOTAL_CAP_BPS = 8000;
    /// @notice All exits together take at most 5% of free liquidity per UTC day, measured
    ///         against current free balance plus today's exits (so deposits during the day
    ///         raise it and claims lower it). Stops an exit wall: a body too large for the
    ///         budget waits for the pool to grow.
    uint256 public constant EXIT_DAILY_BPS = 500;
    /// @notice Exit is a 7-day "changed my mind" option from opening the position, not a
    ///         late-game panic button. Top-ups do not reopen it (no reopening a whole body
    ///         with a dust deposit during a bank run).
    uint256 public constant EXIT_WINDOW = 7 days;
    /// @notice v3 body return: the body (fresh deposits + reinvested referral of the cycle) is locked
    ///         for 30 days, then withdrawPrincipal() pays it out with a 15% fee: 5% to the team,
    ///         10% stays in the pool. One call per day per position, at most 5% of free liquidity each
    ///         (like claims), and all body withdrawals together share a daily budget (BODY_DAILY_BPS).
    ///         v3.2 buckets: a top-up joins the still-locked body (lockedBody) and restarts its lock;
    ///         body that already matured stays matured. withdrawPrincipal() queues the whole matured
    ///         body at once: the position shrinks pro rata (principal and remaining ROI cap x what is
    ///         left / earning body), the rest keeps earning, the queue is paid out over the next calls.
    uint256 public constant PRINCIPAL_LOCK = 30 days;
    uint256 public constant PRINCIPAL_FEE_TEAM_BPS = 500;
    uint256 public constant PRINCIPAL_FEE_POOL_BPS = 1000;
    uint256 public constant MAX_PRINCIPAL_SHARE_BPS = 500;
    uint256 public constant PRINCIPAL_WITHDRAW_COOLDOWN = 1 days;
    /// @notice All body withdrawals together take at most 5% of free liquidity per UTC day, measured
    ///         once: at the first body withdrawal of the day (bodyBudgetToday). A call that does not
    ///         fit gets what is left (partial, like a partial claim); the rest waits for the next UTC
    ///         day. Separate from the exit budget; claims never use or wait for it, so a body run
    ///         is spread out without touching ROI payouts.
    uint256 public constant BODY_DAILY_BPS = 500;

    // ─── Paid perks, paid in the pool token. Never fresh deposits: no referral credits, no epoch
    //     progress, never refunded by exit(). Express is priced on the perk base (see perkBase: the
    //     capital in the position) and covers exactly the base that was paid for.
    //     Every perk price is split like a Jet Pass: 50% stays in the pool's free balance, 50% to the
    //     team reserve (see _pullSplit).
    /// @notice Afterburner: pay 6% of earning principal, get an immediate advance of 5 days of
    ///         earnings at the CURRENT adaptive rate (so it is worth little in a weak pool),
    ///         bounded by the payout cap. Once per 14 days. 50% of the price to the pool, 50% to the team.
    ///         Buying it forfeits exit() for this cycle (else the advance could be reinvested
    ///         into exit-refundable principal).
    uint256 public constant AFTERBURNER_PRICE_BPS = 600;
    uint256 public constant AFTERBURNER_DAYS = 5;
    uint256 public constant AFTERBURNER_COOLDOWN = 14 days;
    /// @notice Express: pay 2% of the perk base; for 30 days (per wallet, survives new cycles)
    ///         claims every 12h, up to 10% of free balance each. Covers the paid base only: a
    ///         position larger than it gets the boost pro rata (expressShareBps), e.g. half the base
    ///         paid -> claims every 18h, up to 7.5%. The part above the normal 5% comes from a shared
    ///         daily express budget of 20% of free balance; once it is spent, express claims fall
    ///         back to 5%. 50% of the price to the pool, 50% to the team.
    uint256 public constant EXPRESS_PRICE_BPS = 200;
    uint256 public constant EXPRESS_DURATION = 30 days;
    uint256 public constant EXPRESS_CLAIM_COOLDOWN = 12 hours;
    uint256 public constant EXPRESS_CLAIM_SHARE_BPS = 1000;
    uint256 public constant EXPRESS_DAILY_BPS = 2000;
    /// @notice Max addresses per pokeMany call (bounded loop: ~65k gas per newly capped position, ~6.5M for a full batch).
    uint256 public constant MAX_POKE_BATCH = 100;

    IExactToken public immutable token;
    address public immutable feeRecipient;
    uint256 public immutable minDeposit;
    uint256 public immutable minRefDeposit;
    uint256 public immutable epoch1Threshold;
    uint256 public immutable epoch2Threshold;
    /// @notice First-line volume (fresh deposits + reinvest turnover of direct referrals
    ///         minus their gross exit refund bases) that opens referral levels 3-5 without a pass. Token units.
    uint256 public immutable rankVolume;
    uint256 public immutable pilotPrice;
    uint256 public immutable captainPrice;
    uint256 public immutable commanderPrice;

    struct Position {
        uint256 principal;      // earning base: deposits + reinvests, rescaled by top-ups, shrunk by body withdrawals
        uint256 freshDeposited; // fresh tokens only: body, exit refund
        uint256 baseCap;        // ROI cap: sum of tranche ceilings at their epochs, minus cuts by body withdrawals
        uint256 reinvested;     // gross earnings reinvested this cycle (fee included; exit basis, never body)
        uint256 paid;           // gross claims + reinvests already consumed
        uint256 accrued;        // unpaid gross earnings; not reserved by the pool
        uint256 indexPaid;      // last settled global index
        bool active;
        bool capped;            // reached cap: principal excluded from the rate denominator
        uint64 unlockAt;        // the locked bucket (lockedBody) matures here: its last top-up + PRINCIPAL_LOCK
        uint64 lastWithdrawAt;  // last withdrawPrincipal that paid (PRINCIPAL_WITHDRAW_COOLDOWN)
        uint256 claimed;        // gross cash claimed this cycle (reduces exit refund)
        uint64 openedAt;        // start of the cycle; exit window counts from here
        uint64 afterburnerAt;   // last afterburner; non-zero forfeits exit for this cycle
        uint256 claimedNet;     // net cash paid by claims this cycle (bounds the exit refund)
        uint256 refReinvested;  // referral balance reinvested this cycle (body and perk base; never refunded by exit)
        uint256 principalWithdrawn; // gross body paid out by withdrawPrincipal (fee included)
        uint256 lockedBody;     // locked bucket: body still locked until unlockAt (ignored once it passed)
        uint256 bodyQueued;     // matured body taken out of earning by withdrawPrincipal, not yet paid out
        uint256 capLeft;        // remaining ROI cap the current principal is sized for (top-up rescale base)
    }

    /// @dev Packed in one slot: the referral walk reads upline and pass with a single SLOAD.
    struct Account {
        address upline;     // fixed on the first deposit
        bool locked;        // upline can no longer be set
        uint8 pass;         // Jet Pass tier, permanent
        uint64 lastClaimAt; // anti-whale claim cooldown, per wallet: survives new cycles
    }

    mapping(address => Position) public positions;
    mapping(address => Account) internal _accounts;
    mapping(address => uint256) public referralBalance;
    /// @notice Direct referrals' fresh deposits + reinvest turnover minus gross exit refund bases.
    mapping(address => uint256) public firstLineVolume;
    /// @notice Express claims active until (per wallet, survives new cycles).
    mapping(address => uint256) public expressUntil;
    /// @notice Perk base the running express covers (see expressShareBps).
    mapping(address => uint256) public expressBase;

    uint256 public pendingReferrals;
    uint256 public pendingFees; // team fees reserved until withdrawFees()
    uint256 public totalActivePrincipal;
    uint256 public lifetimeDeposits; // fresh deposits + reinvest turnover - gross exit refund bases; drives epochs
    uint256 public exitUsedToday;   // exit outflow already taken this UTC day
    uint256 public expressUsedToday; // express claim amount above the normal 5% taken this UTC day
    uint64 public exitDay;          // UTC day of the current exit budget
    uint64 public expressDay;       // UTC day of the current express budget
    uint64 public bodyDay;          // UTC day of bodyBudgetLeft (packs with exitDay/expressDay)
    // Hot slot, read and written by every state-changing call: one cold SLOAD and one SSTORE
    // instead of five slots. Exposed by the views rewardIndex(), lastCheckpoint(),
    // cachedDailyRateBps() with the v2.1 return types. Ranges: the index grows by at most
    // 2.5e25 per day (uint160 lasts > 1e22 years), the rate is <= BASE_DAILY_RATE_BPS.
    uint160 private _rewardIndex;
    uint64 private _lastCheckpoint;
    uint16 private _cachedRate;
    uint8 public epoch;
    uint8 private _locked = 1;
    uint256 public bodyBudgetLeft;  // v3.1: body gross still payable on bodyDay; see bodyBudgetToday()

    /// @notice Fresh deposit; `fee` is the 5% entry fee, `epoch` the epoch whose cap the tranche got.
    event Deposited(address indexed user, uint256 amount, uint256 fee, uint8 epoch);
    /// @notice Upline fixed on the first deposit (never changes).
    event ReferralAssigned(address indexed user, address indexed referrer);
    /// @notice Referral credit to `user` (reserved in pendingReferrals) from a deposit or earnings reinvest by `depositor`, level 1..5.
    event ReferralCredited(address indexed user, address indexed depositor, uint256 amount, uint8 level);
    /// @notice Referral balance cashed out: `gross` debited, `net` (90%) transferred.
    event ReferralWithdrawn(address indexed user, uint256 gross, uint256 net);
    /// @notice Whole referral balance moved into the own position as a tranche at `epoch`.
    event ReferralReinvested(address indexed user, uint256 amount, uint8 epoch);
    /// @notice Pass bought or upgraded to `tier`; `paid` = price difference, split between pool and team.
    ///         `user` is the holder; a pass bought for someone else also emits PassGifted.
    event PassPurchased(address indexed user, uint8 tier, uint256 paid, uint256 toPool, uint256 toTeam);
    /// @notice `payer` paid for the pass of `user` (buyPassFor with user != payer), right after PassPurchased.
    event PassGifted(address indexed user, address indexed payer, uint8 tier, uint256 paid);
    /// @notice Afterburner: `price` paid (`toPool` + `toTeam`, as in PassPurchased), `advance` added
    ///         to accrued earnings.
    event AfterburnerBought(address indexed user, uint256 price, uint256 advance, uint256 toPool, uint256 toTeam);
    /// @notice Express bought or extended until `until`; `price` = `toPool` + `toTeam`.
    event ExpressBought(address indexed user, uint256 price, uint64 until, uint256 toPool, uint256 toTeam);
    /// @notice Claim: `gross` debited from accrued, `net` (90%) transferred; `partialPayout` if limited by liquidity.
    event Claimed(address indexed user, uint256 gross, uint256 net, bool partialPayout);
    /// @notice `amount` of accrued earnings reinvested as a new tranche at `epoch`: `net` (90%) added to
    ///         the earning principal (cap: net x capBps(epoch)), `teamFee` (5%) reserved, `referralPaid`
    ///         credited to uplines (ReferralCredited events before this one), the rest stays in the pool.
    event Reinvested(address indexed user, uint256 amount, uint256 net, uint256 teamFee, uint256 referralPaid, uint8 epoch);
    /// @notice Cycle closed: the whole body was withdrawn and no accrued earnings are left (the last
    ///         withdrawPrincipal or claim). The next deposit or referral reinvest opens a new cycle.
    event PositionCompleted(address indexed user);
    /// @notice The locked bucket (`principal`: positions(user).lockedBody = this top-up plus the body
    ///         that was still locked) is locked until `unlockAt`. Emitted by every deposit and referral
    ///         reinvest; body that had already matured is not in it and stays withdrawable.
    event PrincipalLocked(address indexed user, uint256 principal, uint64 unlockAt);
    /// @notice withdrawPrincipal queued the whole matured body (`amount`): it stopped earning and is paid
    ///         out by this and the next calls; principal and remaining ROI cap shrank by amount /
    ///         (amount + `earningLeft`), `earningLeft` = body that keeps earning (the locked bucket).
    event BodyQueued(address indexed user, uint256 amount, uint256 earningLeft);
    /// @notice Body paid out: `gross` debited from the queue, `net` (85%) transferred, `teamFee` (5%)
    ///         reserved, the rest (10%) stays in the pool; `remaining` = body left in the position
    ///         (queued + still earning).
    event PrincipalWithdrawn(address indexed user, uint256 gross, uint256 net, uint256 teamFee, uint256 remaining);
    /// @notice Early exit: `refund` basis, `net` paid, `teamFee` reserved, `poolKept` stays free. Position deleted.
    event Exited(address indexed user, uint256 refund, uint256 net, uint256 teamFee, uint256 poolKept);
    /// @notice Epoch moved (forwards on deposits, backwards after exits).
    event EpochChanged(uint8 epoch);
    /// @notice Team fees transferred to feeRecipient.
    event FeesWithdrawn(uint256 amount);
    /// @notice Новый цикл от deposit или reinvestReferral: обнуляются поля позиции, открывается окно выхода.
    ///         Express и таймер последнего claim принадлежат кошельку и сохраняются. Событие предшествует
    ///         Deposited или ReferralReinvested той же транзакции.
    event CycleOpened(address indexed user, uint256 principal, uint8 epoch);
    /// @notice Position reached its ROI cap: it earns nothing more and its principal left the
    ///         rate denominator (totalActivePrincipal). Set by any settlement: claim, reinvest, exit,
    ///         a top-up, afterburner, body withdrawal, poke / pokeMany. Not emitted when a cycle is
    ///         deleted by exit.
    event PositionCapped(address indexed user);
    /// @notice A capped position earns again after a top-up, referral reinvest or reinvest. Its
    ///         exhausted principal is dropped: only the new tranche earns (see _uncap).
    event PositionUncapped(address indexed user);
    /// @notice Cached adaptive daily rate changed (see dailyRateBps). Emitted only on change, and
    ///         once in the constructor (BASE_DAILY_RATE_BPS), so the full rate history is in the logs.
    event RateUpdated(uint256 dailyRateBps);

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrant();
        _locked = 2;
        _;
        _locked = 1;
    }

    constructor(
        address token_, address feeRecipient_, uint256 minDeposit_, uint256 minRefDeposit_,
        uint256 epoch1Threshold_, uint256 epoch2Threshold_, uint256 rankVolume_,
        uint256 pilotPrice_, uint256 captainPrice_, uint256 commanderPrice_
    ) {
        if (token_.code.length == 0 || feeRecipient_ == address(0) ||
            minDeposit_ == 0 || minRefDeposit_ < minDeposit_ ||
            epoch1Threshold_ == 0 || epoch2Threshold_ <= epoch1Threshold_ ||
            rankVolume_ < minRefDeposit_ || pilotPrice_ == 0 ||
            captainPrice_ <= pilotPrice_ || commanderPrice_ <= captainPrice_) revert InvalidConfig();
        token = IExactToken(token_);
        feeRecipient = feeRecipient_;
        minDeposit = minDeposit_;
        minRefDeposit = minRefDeposit_;
        epoch1Threshold = epoch1Threshold_;
        epoch2Threshold = epoch2Threshold_;
        rankVolume = rankVolume_;
        pilotPrice = pilotPrice_;
        captainPrice = captainPrice_;
        commanderPrice = commanderPrice_;
        _lastCheckpoint = uint64(block.timestamp);
        _cachedRate = uint16(BASE_DAILY_RATE_BPS);
        emit RateUpdated(BASE_DAILY_RATE_BPS);
        exitDay = type(uint64).max; // sentinel: the first exit always opens a fresh budget
        bodyDay = type(uint64).max; // same for the body budget
    }

    /// @notice Commit tokens. The deposit joins the locked bucket (with the body that is still locked)
    ///         for PRINCIPAL_LOCK; matured body is not relocked. Then it comes back via withdrawPrincipal()
    ///         minus a 15% fee, gradually; within EXIT_WINDOW of opening the cycle the whole position can
    ///         instead leave via exit() (30% fee, 80% cash cap).
    /// @param upline Optional referrer with an active position or any Jet Pass (canBeUpline), fixed permanently on first deposit.
    ///        Referral rewards are paid only while the upline qualifies (see isQualifiedReferrer).
    function deposit(uint256 amount, address upline) external nonReentrant {
        if (amount < minDeposit) revert BelowMinimum();
        Account storage acc = _accounts[msg.sender];
        if (!acc.locked) {
            if (upline != address(0)) {
                if (upline == msg.sender || !canBeUpline(upline)) revert BadReferrer();
                // Edges only point to accounts already locked: no referral cycles. A pass holder
                // that never deposited is locked (without an upline) the first time it is chosen:
                // it has a downline from now on, so it must not pick an upline from that downline.
                Account storage up = _accounts[upline];
                if (!up.locked) up.locked = true;
                acc.upline = upline;
                emit ReferralAssigned(msg.sender, upline);
            }
            acc.locked = true;
        } else if (upline != address(0) && upline != acc.upline) {
            // The upline is fixed: a different one is never silently ignored (e.g. the account was
            // locked by a gifted pass + a downline deposit just before this transaction).
            revert UplineAlreadyFixed();
        }

        _checkpoint();
        (Position storage p, bool opened) = _openOrSettle(msg.sender);

        _pull(amount);

        uint256 fee = (amount * ENTRY_FEE_BPS) / BPS;
        lifetimeDeposits += amount;
        _syncEpoch();
        _addTranche(p, msg.sender, amount, true);
        if (opened) emit CycleOpened(msg.sender, amount, epoch);
        p.freshDeposited += amount;
        _payReferrals(acc.upline, amount, BPS);
        pendingFees += fee;
        _refreshRate();
        emit Deposited(msg.sender, amount, fee, epoch);
        _lock(p, msg.sender, amount);
    }

    /// @notice Claim at most 5% of free liquidity, once a day; unpaid earnings remain accrued.
    function claim() external nonReentrant {
        _checkpoint();
        Position storage p = positions[msg.sender];
        if (!p.active) revert Inactive();
        _settle(p, msg.sender);
        uint256 gross = p.accrued;
        if (gross == 0) revert NoEarnings();
        uint256 share = _expressShare(msg.sender, p); // 0 without express, BPS when fully covered
        uint256 cooldown = CLAIM_COOLDOWN - ((CLAIM_COOLDOWN - EXPRESS_CLAIM_COOLDOWN) * share) / BPS;
        Account storage acc = _accounts[msg.sender];
        // Per wallet, not per cycle: a new cycle (exit + re-deposit, or completion) cannot claim again early.
        if (block.timestamp < uint256(acc.lastClaimAt) + cooldown) revert ClaimCooldown();
        uint256 free = freeBalance();
        uint256 limit = (free * MAX_CLAIM_SHARE_BPS) / BPS; // outflow never exceeds free balance
        if (share != 0 && gross > limit) limit += _expressExtra(free, gross, limit, share);
        bool partialPayout = gross > limit;
        if (partialPayout) gross = limit;
        if (gross == 0) revert NoLiquidity();
        acc.lastClaimAt = uint64(block.timestamp);
        uint256 devFee = (gross * CLAIM_FEE_BPS) / BPS;
        uint256 retained = (gross * CLAIM_POOL_BPS) / BPS;
        uint256 net = gross - devFee - retained;
        p.accrued -= gross;
        p.paid += gross;
        p.claimed += gross;
        p.claimedNet += net;
        if (p.accrued == 0 && _body(p) == 0) _complete(p, msg.sender);
        pendingFees += devFee;
        if (net != 0) _safeTransfer(msg.sender, net);
        _refreshRate();
        emit Claimed(msg.sender, gross, net, partialPayout);
    }

    /// @notice Early exit (v3: kept next to the 30-day body lock as a "changed my mind" option for the
    ///         first week): receive (fresh deposits + reinvested - gross already claimed) minus
    ///         a 30% fee (20% stays in the pool, 10% to the team), but never more than
    ///         80% of fresh deposits minus net claims already received this cycle. Fees round down separately.
    ///         Referral reinvests and pending earnings are forfeited. The position closes. Exits share a daily budget of
    ///         5% of free liquidity, first come first served. Only within EXIT_WINDOW of opening.
    function exit() external nonReentrant {
        _checkpoint();
        Position storage p = positions[msg.sender];
        if (!p.active) revert Inactive();
        if (block.timestamp > uint256(p.openedAt) + EXIT_WINDOW) revert ExitWindowClosed();
        if (p.afterburnerAt != 0) revert ExitForfeited();
        _settle(p, msg.sender); // flags a capped position so the denominator update below is exact
        uint256 basis = p.freshDeposited + p.reinvested; // reinvested: gross, its fee included
        if (p.claimed >= basis) revert NothingToExit();
        uint256 refund = basis - p.claimed;
        uint256 teamFee = (refund * EXIT_TEAM_FEE_BPS) / BPS;
        uint256 net = refund - teamFee - (refund * EXIT_POOL_FEE_BPS) / BPS;
        uint256 cashCap = (p.freshDeposited * EXIT_TOTAL_CAP_BPS) / BPS;
        cashCap = cashCap > p.claimedNet ? cashCap - p.claimedNet : 0;
        if (net > cashCap) {
            // Capped: the team keeps its 10:70 ratio to the net; the rest stays in the pool.
            net = cashCap;
            teamFee = (net * EXIT_TEAM_FEE_BPS) / (BPS - EXIT_TEAM_FEE_BPS - EXIT_POOL_FEE_BPS);
        }
        if (net == 0) revert NothingToExit();
        uint256 outflow = net + teamFee; // the team fee is reserved, so it leaves free balance too

        uint64 today = uint64(block.timestamp / DAY);
        if (today != exitDay) {
            exitDay = today;
            exitUsedToday = 0;
        }
        // free + usedToday = free as if no exit happened today; recomputed on every exit.
        uint256 limit = ((freeBalance() + exitUsedToday) * EXIT_DAILY_BPS) / BPS;
        if (exitUsedToday + outflow > limit) revert ExitLimit();
        exitUsedToday += outflow;
        // A deposit-exit round trip must not cheaply push the epoch forward for everyone.
        // Fresh deposits and reinvests were added to lifetimeDeposits (and the upline's volume);
        // referral reinvest never was. refund <= basis = fresh + reinvested.
        uint256 back = refund;
        lifetimeDeposits -= back;
        _syncEpoch(); // epochs follow net deposits: a round trip cannot lower caps for everyone
        // Same for the upline's rank: an exited deposit no longer counts as team volume.
        // Cannot underflow: every deposit and reinvest of this wallet was added to its upline's volume.
        address up = _accounts[msg.sender].upline;
        if (up != address(0)) firstLineVolume[up] -= back;

        if (!p.capped) totalActivePrincipal -= p.principal;
        delete positions[msg.sender];
        pendingFees += teamFee;
        _safeTransfer(msg.sender, net);
        _refreshRate();
        emit Exited(msg.sender, refund, net, teamFee, refund - net - teamFee);
    }

    /// @notice Withdraw the matured body. Body outside the locked bucket (positions(user).lockedBody until
    ///         unlockAt) is matured; the first call after it matured queues all of it (BodyQueued): it
    ///         stops earning, and the position shrinks pro rata, principal and remaining ROI cap x
    ///         (earning body left / earning body), so the locked bucket keeps earning at the same
    ///         speed and the same remaining multiple. Accrued earnings stay claimable. The queue is paid
    ///         out at most 5% of free liquidity per call, one paying call per
    ///         PRINCIPAL_WITHDRAW_COOLDOWN, within the shared daily body budget (BODY_DAILY_BPS; a call
    ///         gets what is left of it): a large body comes out over several days. Zero payout reverts;
    ///         only withdrawPrincipalChecked allows opting in. 15% fee: 5% to the team, 10% stays in
    ///         the pool. The position closes (PositionCompleted) once the body is out and nothing is
    ///         accrued. See principalQuote, bodyBuckets.
    function withdrawPrincipal() external nonReentrant {
        _withdrawPrincipal(1, type(uint256).max, false);
    }

    /// @notice Вывод с защитой котировки. Если условия не выполнены, позиция и очередь не изменятся.
    /// @param minNet Минимальная сумма на кошелёк после обеих комиссий.
    /// @param deadline Последняя допустимая секунда исполнения (Unix).
    /// @param maxNewQueued Сколько ещё можно вывести из начислений, включая выплачиваемую часть.
    /// @param allowZero Явное согласие на очередь без выплаты. Не отменяет minNet и таймер.
    function withdrawPrincipalChecked(uint256 minNet, uint256 deadline, uint256 maxNewQueued, bool allowZero)
        external nonReentrant
    {
        if (block.timestamp > deadline) revert WithdrawalQuoteChanged();
        _withdrawPrincipal(minNet, maxNewQueued, allowZero);
    }

    function _withdrawPrincipal(uint256 minNet, uint256 maxNewQueued, bool allowZero) internal {
        _checkpoint();
        Position storage p = positions[msg.sender];
        if (!p.active) revert Inactive();
        uint256 body = _body(p);
        if (body == 0) revert NothingToWithdraw();
        if (p.lastWithdrawAt != 0 && block.timestamp < uint256(p.lastWithdrawAt) + PRINCIPAL_WITHDRAW_COOLDOWN) {
            revert WithdrawCooldown();
        }
        uint256 earning = body - p.bodyQueued;
        uint256 matured = earning - _lockedBody(p); // lockedBody <= earning while locked
        if (matured > maxNewQueued) revert WithdrawalQuoteChanged();
        if (matured != 0) {
            _settle(p, msg.sender); // earnings up to now stay accrued
            _shrink(p, msg.sender, matured, earning);
            p.bodyQueued += matured;
            emit BodyQueued(msg.sender, matured, earning - matured);
        } else if (p.bodyQueued == 0) {
            revert StillLocked();
        }
        uint256 gross = (freeBalance() * MAX_PRINCIPAL_SHARE_BPS) / BPS; // outflow never exceeds free balance
        if (gross > p.bodyQueued) gross = p.bodyQueued;
        if (gross == 0) {
            if (matured == 0) revert NoLiquidity();
        } else {
            uint64 today = uint64(block.timestamp / DAY);
            if (today != bodyDay) {
                bodyDay = today;
                bodyBudgetLeft = (freeBalance() * BODY_DAILY_BPS) / BPS; // fixed for the day at its first call
            }
            if (gross > bodyBudgetLeft) gross = bodyBudgetLeft;
            if (gross == 0 && matured == 0) revert BodyBudgetExhausted();
        }
        uint256 teamFee = (gross * PRINCIPAL_FEE_TEAM_BPS) / BPS;
        uint256 net = gross - teamFee - (gross * PRINCIPAL_FEE_POOL_BPS) / BPS;
        if (net < minNet || (net == 0 && !allowZero)) revert WithdrawalQuoteChanged();
        if (gross != 0) {
            bodyBudgetLeft -= gross;
            p.bodyQueued -= gross;
            p.principalWithdrawn += gross;
            p.lastWithdrawAt = uint64(block.timestamp);
            if (gross == body && p.accrued == 0) _complete(p, msg.sender);
            pendingFees += teamFee;
            _safeTransfer(msg.sender, net);
            emit PrincipalWithdrawn(msg.sender, gross, net, teamFee, body - gross);
        }
        _refreshRate();
    }

    /// @notice Reinvest accrued earnings as a new earning tranche (not body): 90% becomes principal
    ///         with its own ROI cap at the current epoch (net x capBps(epoch)); fee 10% of the amount:
    ///         5% to the team, up to 5% to qualified uplines (see REINVEST_REF_SCALE_BPS), the rest
    ///         stays in the pool. The reinvested amount counts as consumed earnings (paid) of the old
    ///         cap, as turnover for epochs and as first-line volume of the upline. Takes all accrued, up
    ///         to the room under MAX_REINVEST_MULTIPLE x the earning body and up to the free balance (the
    ///         fee is reserved out of it). Withdrawing the body later shrinks this tranche pro rata
    ///         too (see withdrawPrincipal). See reinvestQuote.
    function reinvest() external nonReentrant {
        _checkpoint();
        Position storage p = positions[msg.sender];
        if (!p.active) revert Inactive();
        _settle(p, msg.sender);
        uint256 amount = _reinvestAmount(p, p.accrued);
        uint256 teamFee = (amount * REINVEST_TEAM_BPS) / BPS;
        uint256 net = amount - (amount * REINVEST_FEE_BPS) / BPS;
        p.accrued -= amount;
        p.paid += amount;
        p.reinvested += amount;
        lifetimeDeposits += amount;
        _syncEpoch();
        _addTranche(p, msg.sender, net, false); // uncaps a capped position: only the new tranche earns
        uint256 refPaid = _payReferrals(_accounts[msg.sender].upline, amount, REINVEST_REF_SCALE_BPS);
        pendingFees += teamFee;
        _refreshRate();
        emit Reinvested(msg.sender, amount, net, teamFee, refPaid, epoch);
    }

    /// @notice Cash out already-earned referral credits with a 10% tax.
    function withdrawReferral() external nonReentrant {
        uint256 gross = referralBalance[msg.sender];
        if (gross == 0) revert NoReferralBalance();
        _checkpoint();
        referralBalance[msg.sender] = 0;
        pendingReferrals -= gross;
        uint256 devFee = (gross * REF_WITHDRAW_TEAM_BPS) / BPS;
        uint256 net = gross - (gross * REF_WITHDRAW_TAX_BPS) / BPS;
        pendingFees += devFee;
        if (net != 0) _safeTransfer(msg.sender, net);
        _refreshRate();
        emit ReferralWithdrawn(msg.sender, gross, net);
    }

    /// @notice Move the whole referral balance into the own position, tax-free, like a top-up:
    ///         it earns and gets a cap at the current epoch (capBps). It is NOT fresh money:
    ///         no new referral credits up the chain, no entry fee, no epoch progress, no first-line
    ///         volume, and it is never refunded by exit()
    ///         (freshDeposited is untouched), so referral credits cannot be laundered into exits.
    ///         It is body, though: locked like a top-up (joins the locked bucket), then
    ///         withdrawable via withdrawPrincipal() with its 15% fee (more than withdrawReferral()'s 10%).
    ///         Opens a new cycle if the position is closed. Requires at least minDeposit.
    function reinvestReferral() external nonReentrant {
        uint256 amount = referralBalance[msg.sender];
        if (amount == 0) revert NoReferralBalance();
        if (amount < minDeposit) revert BelowMinimum();
        _checkpoint();
        (Position storage p, bool opened) = _openOrSettle(msg.sender);
        referralBalance[msg.sender] = 0;
        pendingReferrals -= amount; // reserve released into free balance, backing the new principal
        p.refReinvested += amount; // perk base only: still never refunded by exit()
        _addTranche(p, msg.sender, amount, true);
        if (opened) emit CycleOpened(msg.sender, amount, epoch);
        _refreshRate();
        emit ReferralReinvested(msg.sender, amount, epoch);
        _lock(p, msg.sender, amount);
    }

    /// @notice Buy or upgrade a Jet Pass (permanent per wallet). An upgrade pays only the price
    ///         difference. 50% of the payment stays in the pool, 50% goes to the team reserve.
    ///         A pass is a partner license: higher referral rates, levels 3-5, and referral
    ///         qualification without a position (see isQualifiedReferrer).
    function buyPass(uint8 tier) external nonReentrant {
        _buyPass(msg.sender, tier);
    }

    /// @notice Buy or upgrade the Jet Pass of `user`, paid by the caller (a gift; same prices and
    ///         split as buyPass). A pass only adds rights to its holder: it changes nothing else in
    ///         the holder's position or account. Not a fresh deposit (no referral credits).
    function buyPassFor(address user, uint8 tier) external nonReentrant {
        // The pool and the token can never withdraw: a pass there would only freeze referral credits.
        if (user == address(0)) revert ZeroAddress();
        if (user == address(this) || user == address(token)) revert BadPassRecipient();
        _buyPass(user, tier);
    }

    function _buyPass(address user, uint8 tier) internal {
        Account storage acc = _accounts[user];
        uint8 current = acc.pass;
        if (tier <= current || tier > PASS_COMMANDER) revert BadPassTier();
        uint256 cost = passPrice(tier) - passPrice(current);
        _checkpoint();
        uint256 toTeam = _pullSplit(cost); // from msg.sender
        acc.pass = tier;
        _refreshRate();
        emit PassPurchased(user, tier, cost, cost - toTeam, toTeam);
        if (user != msg.sender) emit PassGifted(user, msg.sender, tier, cost);
    }

    /// @notice Buy an afterburner (see AFTERBURNER_PRICE_BPS). Near the cap only the remaining
    ///         headroom is advanced and the price shrinks proportionally. The advance is ordinary
    ///         accrued earnings: claimed under the normal limits, forfeited if never claimed.
    function buyAfterburner() external nonReentrant {
        _checkpoint();
        Position storage p = positions[msg.sender];
        if (!p.active) revert Inactive();
        _settle(p, msg.sender);
        if (p.afterburnerAt != 0 && block.timestamp < uint256(p.afterburnerAt) + AFTERBURNER_COOLDOWN) {
            revert PerkCooldown();
        }
        (uint256 price, uint256 advance) = _afterburnerQuote(p, p.accrued);
        if (price == 0) revert NotEarning();
        uint256 toTeam = _pullSplit(price);
        p.afterburnerAt = uint64(block.timestamp);
        p.accrued += advance;
        _settle(p, msg.sender); // an advance that reaches the cap takes the position out of the denominator
        _refreshRate();
        emit AfterburnerBought(msg.sender, price, advance, price - toTeam, toTeam);
    }

    /// @notice Buy or extend express claims (see EXPRESS_PRICE_BPS): 2% of the current perk base
    ///         for EXPRESS_DURATION covering that base. Unused time of a running express is
    ///         converted to the new base (remaining x old base / new base), so base x time is
    ///         never more than what was paid for. See expressQuote.
    ///         Needs an active position, not an earning one: the position is not settled, and a
    ///         capped position can buy it to claim its accrued balance faster (shorter cooldown,
    ///         larger share per claim, the part above 5% within the shared 20% daily express
    ///         budget). Express never adds earnings, never raises the cap and does not uncap.
    ///         Reverts NotEarning only if the price rounds to zero (perk base below 50 wei).
    function buyExpress() external nonReentrant {
        Position storage p = positions[msg.sender];
        if (!p.active) revert Inactive();
        (uint256 price, uint256 until, uint256 base) = _expressQuote(msg.sender, p);
        if (price == 0) revert NotEarning();
        _checkpoint();
        uint256 toTeam = _pullSplit(price);
        expressUntil[msg.sender] = until;
        expressBase[msg.sender] = base;
        _refreshRate();
        emit ExpressBought(msg.sender, price, uint64(until), price - toTeam, toTeam);
    }

    /// @notice Pull-based team fees: anyone may push them to the immutable recipient.
    ///         If the recipient is ever blocked by the token issuer, user flows keep working.
    function withdrawFees() external nonReentrant {
        uint256 amount = pendingFees;
        if (amount == 0) revert NoFees();
        pendingFees = 0; // free balance is unchanged: balance and reserve fall equally
        _safeTransfer(feeRecipient, amount);
        emit FeesWithdrawn(amount);
    }

    /// @notice Permissionless settlement of any position. Lets anyone remove a capped
    ///         but unclaimed position from the rate denominator; harmless to its owner.
    function poke(address user) external nonReentrant {
        Position storage p = positions[user];
        if (!p.active) revert Inactive();
        _checkpoint();
        _settle(p, user);
        _refreshRate();
    }

    /// @notice Batch poke for keepers: settles every listed position that has reached its cap,
    ///         taking it out of the rate denominator (PositionCapped). Inactive, already capped and
    ///         still earning positions are skipped silently and left untouched, as are duplicates.
    ///         Permissionless and harmless to the owners, like poke. At most MAX_POKE_BATCH addresses.
    /// @return capped Number of positions capped by this call (eth_call it first: 0 = nothing to do).
    function pokeMany(address[] calldata users) external nonReentrant returns (uint256 capped) {
        if (users.length > MAX_POKE_BATCH) revert BatchTooLarge();
        _checkpoint();
        uint256 index = _rewardIndex;
        for (uint256 i; i < users.length; ++i) {
            Position storage p = positions[users[i]];
            if (!p.active || p.capped) continue;
            if (p.paid + p.accrued + _newEarnings(p, index) < p.baseCap) continue;
            _settle(p, users[i]); // reaches the cap: sets capped
            ++capped;
        }
        _refreshRate();
    }

    /// @notice Gross payout cap of a new tranche in epoch `e`, in bps of its amount.
    function capBps(uint8 e) public pure returns (uint256) {
        if (e == 0) return EPOCH0_CAP_BPS;
        if (e == 1) return EPOCH1_CAP_BPS;
        return EPOCH2_CAP_BPS;
    }

    /// @notice Token balance minus reserved referral credits and team fees: the money claims and exits may use.
    function freeBalance() public view returns (uint256) {
        uint256 bal = token.balanceOf(address(this));
        uint256 reserved = pendingReferrals + pendingFees;
        return bal > reserved ? bal - reserved : 0;
    }

    /// @notice Current adaptive daily rate: 2.5% x min(1, coverage / 50%), floor 0.25%, where coverage =
    ///         free liquidity / earning principal (bodies being withdrawn no longer earn and are not
    ///         counted). Returns 2.5% when nothing earns (totalActivePrincipal == 0), so it is not a
    ///         pool-health metric on its own.
    function dailyRateBps() public view returns (uint256) {
        uint256 base = BASE_DAILY_RATE_BPS;
        if (totalActivePrincipal == 0) return base;
        uint256 rate = (base * freeBalance() * BPS) / (totalActivePrincipal * FULL_RATE_COVERAGE_BPS);
        if (rate > base) return base;
        return rate < MIN_DAILY_RATE_BPS ? MIN_DAILY_RATE_BPS : rate;
    }

    /// @notice Global earnings index (INDEX_SCALE per 100% of principal) at lastCheckpoint.
    function rewardIndex() external view returns (uint256) {
        return _rewardIndex;
    }

    /// @notice Timestamp of the last global checkpoint (any state-changing call except withdrawFees).
    function lastCheckpoint() external view returns (uint64) {
        return _lastCheckpoint;
    }

    /// @notice Daily rate in bps that accrues from lastCheckpoint until the next call refreshes it
    ///         (dailyRateBps() as of the last state-changing call; see RateUpdated).
    function cachedDailyRateBps() external view returns (uint256) {
        return _cachedRate;
    }

    /// @notice Upline of `user` (address(0) if none).
    function referrer(address user) external view returns (address) {
        return _accounts[user].upline;
    }

    /// @notice True once `user` has deposited or has been chosen as an upline (pass holder):
    ///         its own upline can no longer be set.
    function referrerLocked(address user) external view returns (bool) {
        return _accounts[user].locked;
    }

    /// @notice Time of the last claim of `user` (0 = never). The claim cooldown counts from it
    ///         per wallet, across cycles.
    function lastClaimAt(address user) external view returns (uint64) {
        return _accounts[user].lastClaimAt;
    }

    /// @notice Jet Pass tier of `user` (PASS_NONE..PASS_COMMANDER).
    function passTier(address user) external view returns (uint8) {
        return _accounts[user].pass;
    }

    /// @notice Full price of a pass tier (0 for PASS_NONE).
    function passPrice(uint8 tier) public view returns (uint256) {
        if (tier == PASS_NONE) return 0;
        if (tier == PASS_PILOT) return pilotPrice;
        if (tier == PASS_CAPTAIN) return captainPrice;
        if (tier == PASS_COMMANDER) return commanderPrice;
        revert BadPassTier();
    }

    /// @notice Levels 3-5 are open: first-line volume reached rankVolume, or any pass.
    function rankUnlocked(address user) public view returns (bool) {
        return _accounts[user].pass != PASS_NONE || firstLineVolume[user] >= rankVolume;
    }

    /// @notice Rate `user` would earn at `level` (1..5), ignoring isQualifiedReferrer; 0 outside 1..5.
    function referralBps(address user, uint256 level) public view returns (uint256) {
        if (level == 0 || level > REF_LEVELS) return 0;
        if (level == 1) {
            uint8 pass = _accounts[user].pass;
            return pass == PASS_COMMANDER ? REF_L1_COMMANDER_BPS : pass == PASS_CAPTAIN ? REF_L1_CAPTAIN_BPS : REF_L1_BPS;
        }
        if (level == 2) return REF_L2_BPS;
        if (!rankUnlocked(user)) return 0;
        return level == 3 ? REF_L3_BPS : level == 4 ? REF_L4_BPS : REF_L5_BPS;
    }

    /// @notice Any active position or any Jet Pass can be chosen as an upline, so a referral link
    ///         always works; rewards still require isQualifiedReferrer at the time of each deposit.
    function canBeUpline(address user) public view returns (bool) {
        return positions[user].active || _accounts[user].pass != PASS_NONE;
    }

    /// @notice Receives referral rewards: any Jet Pass holder (a partner license, no position
    ///         needed), or an active, still-earning position (below its ROI cap) whose earning body
    ///         (fresh deposits + reinvested referral of this cycle, minus body queued or paid out) and
    ///         earning principal are both >= minRefDeposit.
    ///         Levels 3-5 additionally need rankUnlocked (see referralBps).
    function isQualifiedReferrer(address user) public view returns (bool) {
        if (_accounts[user].pass != PASS_NONE) return true;
        Position storage p = positions[user];
        // Earning principal too: a dust top-up on an exhausted position does not restore rights.
        // Body queued for withdrawal no longer earns: it does not count either.
        return p.active && _body(p) - p.bodyQueued >= minRefDeposit && p.principal >= minRefDeposit &&
            p.paid + p.accrued + _newEarnings(p, _indexNow()) < p.baseCap;
    }

    /// @notice The whole position as a struct (same data as the `positions` getter, but one
    ///         return value: callers and tools need neither a 20-field tuple nor via-IR).
    ///         Stored state: `accrued` is settled only up to the last action on this position,
    ///         see pendingEarnings for the live value.
    function getPosition(address user) external view returns (Position memory) {
        return positions[user];
    }

    /// @notice Accrued plus not yet settled earnings (gross), bounded by the position's cap. Not a promise of payment.
    function pendingEarnings(address user) external view returns (uint256) {
        Position storage p = positions[user];
        if (!p.active) return 0;
        return p.accrued + _newEarnings(p, _indexNow());
    }

    /// @notice Цена и аванс Afterburner. Без активной позиции — (0, 0), покупка вернёт Inactive.
    ///         При исчерпанном лимите — (0, 0), покупка вернёт NotEarning, если прошёл таймер.
    ///         Ignores the cooldown; see positions(user).afterburnerAt.
    function afterburnerQuote(address user) external view returns (uint256 price, uint256 advance) {
        Position storage p = positions[user];
        if (!p.active) return (0, 0);
        return _afterburnerQuote(p, p.accrued + _newEarnings(p, _indexNow()));
    }

    /// @notice Capital the Express price is based on: fresh deposits plus reinvested referral of this
    ///         cycle (body withdrawals do not lower it), or the earning principal if larger (reinvested).
    function perkBase(address user) external view returns (uint256) {
        Position storage p = positions[user];
        return p.active ? _perkBase(p) : 0;
    }

    /// @notice Price of express bought now and the resulting expiry (0, 0 without a position).
    ///         Non-zero for a capped position too: express stays purchasable (see buyExpress).
    function expressQuote(address user) external view returns (uint256 price, uint256 until) {
        Position storage p = positions[user];
        if (!p.active) return (0, 0);
        (price, until,) = _expressQuote(user, p);
    }

    /// @notice Express boost of the next claim in bps: BPS when the running express covers the
    ///         whole perk base, pro rata below it, 0 when expired or without a position.
    ///         Claim cooldown = 24h - 12h x share, claim limit = 5% + 5% x share of free balance.
    function expressShareBps(address user) external view returns (uint256) {
        Position storage p = positions[user];
        return p.active ? _expressShare(user, p) : 0;
    }

    /// @notice Most a position can still receive as gross cash claims this cycle, plus what it already
    ///         claimed (ROI only; the body comes back separately via withdrawPrincipal): the ROI cap
    ///         minus earnings reinvested (they were consumed, not paid in cash).
    function cashPayoutCap(address user) external view returns (uint256) {
        Position storage p = positions[user];
        return p.active ? p.baseCap - p.reinvested : 0; // reinvested <= paid <= baseCap
    }

    /// @notice ROI accounting ceiling: baseCap (all tranche caps, reinvests included, minus cuts by body
    ///         withdrawals). paid + accrued never exceed it; show cashPayoutCap to users.
    function maxPayout(address user) external view returns (uint256) {
        Position storage p = positions[user];
        return p.active ? p.baseCap : 0;
    }

    /// @notice Body still in the position (fresh deposits + reinvested referral of this cycle minus
    ///         what withdrawPrincipal already paid out, gross; queued body included). 0 without a position.
    function principalOf(address user) external view returns (uint256) {
        Position storage p = positions[user];
        return p.active ? _body(p) : 0;
    }

    /// @notice Indicative quote (check availableAt separately; zero net requires explicit consent): `body` = body in the position (queued + earning),
    ///         `gross` paid from queued + matured body (<= 5% of free liquidity and <= bodyBudgetToday();
    ///         0 while all of it is locked), `net` received (85%), and the earliest time a call can pay
    ///         (max(unlockAt if nothing is matured or queued, last withdrawal + cooldown, next UTC midnight
    ///         if today's body budget is used up); in the past = now). All 0 without a body.
    ///         Not a promise: other claims and withdrawals in between lower free liquidity.
    function principalQuote(address user)
        external view returns (uint256 body, uint256 gross, uint256 net, uint256 availableAt)
    {
        Position storage p = positions[user];
        if (!p.active) return (0, 0, 0, 0);
        body = _body(p);
        if (body == 0) return (0, 0, 0, 0);
        uint256 out = body - _lockedBody(p); // queued + matured
        if (out == 0) return (body, 0, 0, p.unlockAt);
        gross = (freeBalance() * MAX_PRINCIPAL_SHARE_BPS) / BPS;
        if (gross > out) gross = out;
        uint256 budget = bodyBudgetToday();
        if (gross > budget) gross = budget;
        net = gross - (gross * PRINCIPAL_FEE_TEAM_BPS) / BPS - (gross * PRINCIPAL_FEE_POOL_BPS) / BPS;
        if (p.lastWithdrawAt != 0) availableAt = uint256(p.lastWithdrawAt) + PRINCIPAL_WITHDRAW_COOLDOWN;
        // Budget used up today: the earliest call that can pay is at the next UTC midnight.
        uint256 nextDay = (block.timestamp / DAY + 1) * DAY;
        if (budget == 0 && availableAt < nextDay) availableAt = nextDay;
    }

    /// @notice The body by bucket: `locked` (positions(user).lockedBody until `unlockAt`, earning),
    ///         `matured` (earning, queued by the next withdrawPrincipal), `queued` (no longer earning,
    ///         being paid out). locked + matured + queued = principalOf(user). All 0 without a position.
    function bodyBuckets(address user)
        external view returns (uint256 locked, uint256 matured, uint256 queued, uint64 unlockAt)
    {
        Position storage p = positions[user];
        if (!p.active) return (0, 0, 0, 0);
        locked = _lockedBody(p);
        queued = p.bodyQueued;
        matured = _body(p) - queued - locked;
        unlockAt = locked != 0 ? p.unlockAt : 0;
    }

    /// @notice reinvest() if called now: `amount` taken from accrued earnings (all of it, up to the
    ///         room under MAX_REINVEST_MULTIPLE x earning body and up to the free balance), `net` added
    ///         to principal, `fee` (10%, of which 5% team and up to 5% referral), `room` = principal still
    ///         addable under the ceiling. amount is 0 when reinvest() would revert.
    function reinvestQuote(address user)
        external view returns (uint256 amount, uint256 net, uint256 fee, uint256 room)
    {
        Position storage p = positions[user];
        if (!p.active) return (0, 0, 0, 0);
        uint256 accrued = p.accrued + _newEarnings(p, _indexNow());
        bool capped = p.capped || p.paid + accrued >= p.baseCap;
        uint256 ceiling = (_body(p) - p.bodyQueued) * MAX_REINVEST_MULTIPLE;
        uint256 principal = capped ? 0 : p.principal;
        room = ceiling > principal ? ceiling - principal : 0;
        amount = (room * BPS) / (BPS - REINVEST_FEE_BPS);
        if (amount > accrued) amount = accrued;
        uint256 free = freeBalance();
        if (amount > free) amount = free;
        fee = (amount * REINVEST_FEE_BPS) / BPS;
        net = amount - fee;
    }

    /// @notice Body gross still payable today by all withdrawPrincipal calls together: what is left of
    ///         today's budget, or BODY_DAILY_BPS of free liquidity if nobody has withdrawn a body today.
    function bodyBudgetToday() public view returns (uint256) {
        if (block.timestamp / DAY != bodyDay) return (freeBalance() * BODY_DAILY_BPS) / BPS;
        return bodyBudgetLeft;
    }

    function _checkpoint() internal {
        _rewardIndex = uint160(_indexNow()); // < 2^160 for > 1e22 years, see the declaration
        _lastCheckpoint = uint64(block.timestamp);
    }

    function _indexNow() internal view returns (uint256) {
        return uint256(_rewardIndex) +
            uint256(_cachedRate) * (block.timestamp - _lastCheckpoint) * INDEX_SCALE / (BPS * DAY);
    }

    function _refreshRate() internal {
        uint256 rate = dailyRateBps(); // <= BASE_DAILY_RATE_BPS: fits uint16
        if (rate != _cachedRate) {
            _cachedRate = uint16(rate);
            emit RateUpdated(rate);
        }
    }

    function _settle(Position storage p, address user) internal {
        uint256 index = _rewardIndex;
        p.accrued += _newEarnings(p, index);
        p.indexPaid = index;
        if (!p.capped && p.paid + p.accrued >= p.baseCap) {
            // Earns nothing more: stop diluting the rate for everyone else.
            p.capped = true;
            totalActivePrincipal -= p.principal;
            emit PositionCapped(user);
        }
    }

    /// @dev Exhausted principal has already earned its whole cap: only the new tranche
    ///      (deposit or reinvest) earns again. Prevents a capped whale from re-inflating
    ///      the rate denominator with a minimum deposit.
    function _uncap(Position storage p, address user) internal {
        if (p.capped) {
            p.capped = false;
            p.principal = 0;
            emit PositionUncapped(user);
        }
    }

    function _newEarnings(Position storage p, uint256 index) internal view returns (uint256) {
        uint256 cap = p.baseCap;
        uint256 already = p.paid + p.accrued;
        if (already >= cap) return 0;
        uint256 earned = p.principal * (index - p.indexPaid) / INDEX_SCALE;
        uint256 remaining = cap - already;
        return earned < remaining ? earned : remaining;
    }

    /// @dev v3: a cycle closes once the body is fully withdrawn (then principal is 0: the last queued
    ///      body shrank it to 0) and nothing is accrued: the last withdrawPrincipal() or the claim() that
    ///      empties `accrued` after it. Reaching the ROI cap alone does not close the cycle (the body is
    ///      still in it).
    function _complete(Position storage p, address user) internal {
        p.active = false;
        emit PositionCompleted(user);
    }

    /// @dev Settles an active position, or opens a new cycle in place of a completed one
    ///      (a completed cycle has no unpaid earnings). Caller must _checkpoint() first, and emit
    ///      CycleOpened once the first tranche is added when `opened`.
    function _openOrSettle(address user) internal returns (Position storage p, bool opened) {
        p = positions[user];
        if (p.active) {
            _settle(p, user);
        } else {
            delete positions[user];
            p.active = true;
            p.indexPaid = _rewardIndex;
            p.openedAt = uint64(block.timestamp);
            opened = true;
        }
    }

    /// @dev New earning tranche with a cap at the current epoch. Settled position required.
    ///      Top-ups (`rescale`: fresh deposit, reinvested referral): used-up capital stops earning: an
    ///      exhausted position keeps nothing (_uncap), a partly used one keeps principal x remaining /
    ///      capLeft (the remaining cap it was sized for at its last top-up), so the old principal cannot
    ///      fill the new tranche's cap. The kept part still earns the old remaining entitlement, but its
    ///      speed drops by remaining / capLeft too. v3.2: capLeft instead of the whole cap, so usage is
    ///      counted once (v3.1 recounted it on every top-up: frequent small top-ups shrank the principal
    ///      far below what was left). Reinvest does not rescale: it only adds its tranche, and the old
    ///      Реинвест сохраняет скорость. После выхода эпоха может откатиться: знаменатель нужно
    ///      пересчитать в обе стороны. При одинаковой эпохе новых траншей, сумме и времени следующий
    ///      долив сохранит не больше kept + amount (округление знаменателя вверх, капитала вниз).
    function _addTranche(Position storage p, address user, uint256 amount, bool rescale) internal {
        uint256 left = p.baseCap - p.paid - p.accrued; // settled: paid + accrued <= baseCap
        uint256 cap = (amount * capBps(epoch)) / BPS;
        if (p.capped) {
            _uncap(p, user);
            p.capLeft = 0; // left == 0
        } else if (rescale) {
            if (p.principal != 0) {
                uint256 kept = (p.principal * left) / p.capLeft; // not capped: 0 < left <= capLeft
                totalActivePrincipal -= p.principal - kept;
                p.principal = kept;
            }
            p.capLeft = left;
        } else if (p.principal != 0) {
            // reinvest (amount > 0): kept <= principal, so the new capLeft >= left + cap (left <= capLeft holds)
            uint256 kept = (p.principal * left) / p.capLeft;
            uint256 d = kept + amount;
            uint256 numerator = (p.principal + amount) * (left + cap);
            // Сохраняем исходную шкалу, если она уже даёт ровно d после округления.
            // Иначе ceil(numerator / d) гарантирует, что следующий долив не сохранит больше d.
            if (numerator / (p.capLeft + cap) != d) p.capLeft = (numerator + d - 1) / d - cap;
        }
        p.principal += amount;
        p.baseCap += cap;
        p.capLeft += cap;
        totalActivePrincipal += amount;
    }

    /// @dev Takes `amount` of the `earning` body out of earning (settled position): principal, remaining
    ///      cap and capLeft all scale by (earning - amount) / earning, rounded down, so the rest keeps its
    ///      speed and remaining multiple, and the cap never grows. At 0 the position caps (_settle).
    function _shrink(Position storage p, address user, uint256 amount, uint256 earning) internal {
        uint256 keep = earning - amount;
        uint256 left = p.baseCap - p.paid - p.accrued;
        p.baseCap -= left - (left * keep) / earning;
        p.capLeft = (p.capLeft * keep) / earning;
        uint256 kept = (p.principal * keep) / earning;
        if (!p.capped) totalActivePrincipal -= p.principal - kept;
        p.principal = kept;
        _settle(p, user); // no new earnings (already settled); caps the position if nothing is left
    }

    /// @dev Gross amount reinvest() takes from `accrued` (settled); reverts when it would be 0.
    function _reinvestAmount(Position storage p, uint256 accrued) internal view returns (uint256 amount) {
        if (accrued == 0) revert NoEarnings();
        uint256 ceiling = (_body(p) - p.bodyQueued) * MAX_REINVEST_MULTIPLE;
        uint256 principal = p.capped ? 0 : p.principal; // _uncap drops an exhausted principal
        if (principal >= ceiling) revert NoRoomToReinvest();
        // The largest amount whose net (amount - fee, fee rounded down) still fits the room.
        amount = ((ceiling - principal) * BPS) / (BPS - REINVEST_FEE_BPS);
        if (amount > accrued) amount = accrued;
        uint256 free = freeBalance(); // the fee (<= 10% of amount) is reserved out of free balance
        if (amount > free) amount = free;
        if (amount == 0) revert NoLiquidity();
    }

    /// @dev Body still in the position: fresh deposits + reinvested referral of the cycle - withdrawn.
    function _body(Position storage p) internal view returns (uint256) {
        return p.freshDeposited + p.refReinvested - p.principalWithdrawn;
    }

    /// @dev Adds `amount` to the locked bucket and restarts its lock: no money becomes withdrawable
    ///      sooner than PRINCIPAL_LOCK after it entered, and a top-up never shortens a running lock.
    ///      Body whose lock already passed stays matured (outside the bucket).
    function _lock(Position storage p, address user, uint256 amount) internal {
        uint64 until = uint64(block.timestamp + PRINCIPAL_LOCK);
        p.lockedBody = block.timestamp < p.unlockAt ? p.lockedBody + amount : amount;
        p.unlockAt = until;
        emit PrincipalLocked(user, p.lockedBody, until);
    }

    /// @dev Locked bucket as of now (0 once unlockAt passed).
    function _lockedBody(Position storage p) internal view returns (uint256) {
        return block.timestamp < p.unlockAt ? p.lockedBody : 0;
    }

    /// @dev Bounded walk: at most REF_LEVELS uplines. Credits are reserved out of the fresh
    ///      deposit itself (max 16% + 5% entry fee), or out of free balance for a reinvest (max 5% +
    ///      5% team of an amount <= free balance: _reinvestAmount), so reserves stay backed.
    ///      `scale` in bps of the level rates: BPS for deposits, REINVEST_REF_SCALE_BPS for reinvests.
    function _payReferrals(address up, uint256 amount, uint256 scale) internal returns (uint256 total) {
        if (up == address(0)) return 0;
        firstLineVolume[up] += amount;
        for (uint256 level = 1; level <= REF_LEVELS && up != address(0); ++level) {
            uint256 bps = referralBps(up, level);
            if (bps != 0 && isQualifiedReferrer(up)) {
                uint256 credit = (amount * bps * scale) / (BPS * BPS);
                if (credit != 0) {
                    total += credit;
                    referralBalance[up] += credit;
                    pendingReferrals += credit;
                    emit ReferralCredited(up, msg.sender, credit, uint8(level));
                }
            }
            up = _accounts[up].upline;
        }
    }

    /// @dev `accrued` must be settled to now. Capped or zero-principal positions quote (0, 0).
    function _afterburnerQuote(Position storage p, uint256 accrued) internal view returns (uint256 price, uint256 advance) {
        uint256 cap = p.baseCap;
        if (p.capped || p.paid + accrued >= cap) return (0, 0);
        price = (p.principal * AFTERBURNER_PRICE_BPS) / BPS;
        advance = (p.principal * _cachedRate * AFTERBURNER_DAYS) / BPS;
        uint256 room = cap - p.paid - accrued;
        if (advance > room) {
            price = (price * room) / advance;
            advance = room;
        }
    }

    function _perkBase(Position storage p) internal view returns (uint256) {
        uint256 capital = p.freshDeposited + p.refReinvested;
        return p.principal > capital ? p.principal : capital;
    }

    /// @dev New express covers `base` for EXPRESS_DURATION plus the unused time of the old one
    ///      converted at old base / new base (base x time is conserved, never increased).
    function _expressQuote(address user, Position storage p)
        internal view returns (uint256 price, uint256 until, uint256 base)
    {
        base = _perkBase(p);
        price = (base * EXPRESS_PRICE_BPS) / BPS;
        uint256 left = expressUntil[user];
        left = left > block.timestamp ? ((left - block.timestamp) * expressBase[user]) / base : 0;
        until = block.timestamp + left + EXPRESS_DURATION;
    }

    /// @dev Share of the express boost in bps: paid base / current perk base, at most BPS.
    function _expressShare(address user, Position storage p) internal view returns (uint256) {
        if (block.timestamp >= expressUntil[user]) return 0;
        uint256 paidBase = expressBase[user];
        uint256 base = _perkBase(p);
        return paidBase >= base ? BPS : (paidBase * BPS) / base;
    }

    /// @dev Epoch from current net lifetime deposits; may go back after exits. Caps of tranches
    ///      already opened never change.
    function _syncEpoch() internal {
        uint256 life = lifetimeDeposits;
        uint8 e = life >= epoch2Threshold ? 2 : life >= epoch1Threshold ? 1 : 0;
        if (e != epoch) {
            epoch = e;
            emit EpochChanged(e);
        }
    }

    /// @dev Express part of a claim above the normal limit (pro rata to `share`), taken from the shared
    ///      daily budget (measured like the exit budget: free balance plus what express already took today).
    function _expressExtra(uint256 free, uint256 gross, uint256 normal, uint256 share) internal returns (uint256 extra) {
        uint64 today = uint64(block.timestamp / DAY);
        if (today != expressDay) {
            expressDay = today;
            expressUsedToday = 0;
        }
        uint256 boosted = (free * (MAX_CLAIM_SHARE_BPS + ((EXPRESS_CLAIM_SHARE_BPS - MAX_CLAIM_SHARE_BPS) * share) / BPS)) / BPS;
        extra = (gross < boosted ? gross : boosted) - normal;
        uint256 budget = ((free + expressUsedToday) * EXPRESS_DAILY_BPS) / BPS;
        uint256 left = budget > expressUsedToday ? budget - expressUsedToday : 0;
        if (extra > left) extra = left; // budget spent: fall back towards the normal 5%
        expressUsedToday += extra;
    }

    /// @dev Exact-amount pull: fee-on-transfer and rebasing tokens are rejected.
    function _pull(uint256 amount) internal {
        uint256 beforeBalance = token.balanceOf(address(this));
        _tokenCall(abi.encodeWithSelector(IExactToken.transferFrom.selector, msg.sender, address(this), amount));
        if (token.balanceOf(address(this)) != beforeBalance + amount) revert UnsupportedToken();
    }

    /// @dev Pulls a pass or perk payment and reserves half of it for the team. The odd wei stays in
    ///      the pool. Free balance grows by amount - toTeam, never falls: no reserve is left unbacked.
    function _pullSplit(uint256 amount) internal returns (uint256 toTeam) {
        _pull(amount);
        toTeam = amount / 2;
        pendingFees += toTeam;
    }

    function _safeTransfer(address to, uint256 amount) internal {
        _tokenCall(abi.encodeWithSelector(IExactToken.transfer.selector, to, amount));
    }

    function _tokenCall(bytes memory data) internal {
        (bool ok, bytes memory result) = address(token).call(data);
        if (!ok || (result.length != 0 && (result.length != 32 || !abi.decode(result, (bool))))) {
            revert TokenTransferFailed();
        }
    }
}
