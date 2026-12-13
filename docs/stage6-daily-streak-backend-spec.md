# Stage 6 Daily Streaks — Backend Implementation Specification

Status: Daily Streak state/claim RPCs are applied in Preview; `gameplay-actions` v8 is ACTIVE and matches branch source. The approved Days 8–30 ZAP amount is 10–20 whole ZAP (corrected by migration `20261117161031`). UI source is committed and CI type-check/lint/build passed; current Vercel Preview deployment is behind the branch. No live player claim was created during this audit.
Target: Preview only, active branch `security/trusted-gameplay-migration`.
Scope: Daily Streak reward claim and progression. Mystery Discovery and Expeditions are separate follow-on services.

## 1. Approved player-facing rules

### Days 1–7
One successful claim per streak day, with guaranteed ZP:

| Streak day | Reward |
|---:|---:|
| 1 | 100 ZP |
| 2 | 200 ZP |
| 3 | 300 ZP |
| 4 | 400 ZP |
| 5 | 500 ZP |
| 6 | 600 ZP |
| 7 | 700 ZP |

### Days 8–30
Each eligible daily claim selects exactly one outcome from this distribution:

| Outcome | Probability | Reward detail |
|---|---:|---|
| ZAP | 35% | Random whole-number amount from 10 to 20 ZAP |
| Boost | 34% | Daily Streak boost entitlement: 2× Fragment Mining for 6 hours from activation; boosts do not stack or extend an active boost |
| Mystery Box | 30% | One box: 80% Standard / 20% Premium selection probability; Standard excludes ZAP and the 2× Fragment Mining boost; Premium has separate 10% chances of 1–10 whole ZAP and the 2× Fragment Mining boost; both exclude temporary Agent 1 access |
| Temporary mining agent | 1% | One free Agent 1 entitlement lasting 24 hours |

The 1% chance is the chance of the temporary mining-agent outcome on each Day 8–30 reward draw. Other reward outcomes do not have to include ZAP.

### Streak continuity
- A player may claim once per UTC calendar day.
- A missed UTC calendar day resets the next eligible claim to Day 1.
- Day 30 completes the cycle; the next eligible daily claim begins a new cycle at Day 1.
- The client never supplies the player ID, claim date, streak day, reward type, reward amount, odds, or expiry.

UTC midnight is approved. The database derives the claim date from its UTC clock; the client cannot supply or override the timezone or claim date.

## 2. Preview schema findings

Read-only inspection of Preview project `lchkctclxzwwvfwosava` found:
- Existing trusted ZP infrastructure: `player_economy`, `economy_ledger`, `daily_uplink_claims`, and `claim_daily_uplink(uuid)`.
- Existing authenticated gameplay entry point: `supabase/functions/gameplay-actions/index.ts`.
- Existing temporary/paid agent rental records: `player_agent_rentals` and `agent_rental_payment_intents`.
- Existing event participation has a `progress jsonb` field and event definitions include `reward_zap`.

At the initial design snapshot, no dedicated Daily Streak state or claim ledger was found. The subsequent Preview migrations created the private Daily Streak state/claim ledger, ZAP wallet/ledger, reward entitlements, and Mystery Box inventory. Paid agent rental rows remain unsuitable for representing a free 24-hour Agent 1 reward.

## 3. Proposed trusted data model

Create a streak state table keyed by player:
- `player_id` primary key and FK to the authenticated player.
- `current_streak_day` constrained to 0–30.
- `best_streak_day` constrained to 0–30.
- `last_claim_date` UTC date, nullable before first claim.
- `cycle_completed_at` nullable timestamp.
- `updated_at`.

Create an immutable streak claim ledger:
- Server-generated claim UUID.
- `player_id`, UTC `claim_date`, and awarded `streak_day`.
- `reward_type`, `reward_amount` where applicable, and immutable reward metadata.
- `claimed_at`.
- Unique constraint on `(player_id, claim_date)` to prevent duplicate daily claims.
- Unique claim reference used by downstream reward/inventory writes.

Reward grants and claim records must commit atomically. For Days 1–7, credit ZP and insert the existing `economy_ledger` row in the same database transaction. For Days 8–30, store the server-selected outcome and create a corresponding reward entitlement. ZAP is credited through the private ZAP wallet and ledger created by the Mystery Box migration, in the same transaction as the Daily Streak claim. Boost, box, and free-agent outcomes need explicit entitlement records with expiry and redemption/activation state; do not fake these as ZP or as paid rental payments.

All new tables in the exposed `public` schema must have RLS enabled and direct client writes revoked. Do not expose service-role credentials. Keep privileged RPC execution restricted to `service_role`, called only after the Edge Function authenticates the bearer token and derives the player ID from the authenticated user's player profile.

## 4. Atomic claim algorithm

Inside one transaction:
1. Derive the UTC claim date from the database clock.
2. Lock the player's streak-state row (create it if absent).
3. If a claim already exists for this player/date, return the recorded result without granting anything again.
4. Compute the next streak day:
   - No prior claim: Day 1.
   - Last claim date equals yesterday: increment the previous day.
   - Last claim date is earlier than yesterday: reset to Day 1.
   - If the prior claimed day was Day 30: start a new cycle at Day 1.
5. For Days 1–7, use the fixed ZP amount from the approved table.
6. For Days 8–30, use a cryptographically secure server-side draw with integer basis-point buckets: ZAP 3500, boost 3400, box 3000, temporary agent 100. Persist the draw result; never reroll on retry.
7. Apply the relevant verified balance or entitlement grant. If the required currency/entitlement subsystem is not ready, fail closed rather than recording a claim with an unfulfilled reward.
8. Insert the immutable claim row, update streak state and best streak, and commit all writes together.
9. Return the recorded day, reward, claim date, and next eligibility timestamp.

Concurrency must be safe: simultaneous requests for the same player/day must result in exactly one claim and one grant. Retries return the original recorded outcome.

## 5. Edge Function integration

Extend `gameplay-actions` with a minimal action such as `claim_daily_streak`.
- Require a valid Supabase bearer token.
- Derive `player_id` from the authenticated user, never from request JSON.
- Accept no client-provided reward, day, date, odds, or currency.
- Call one trusted database RPC for the entire atomic claim.
- Return the authoritative result and map already-claimed/conflict responses without rerolling.
- Keep GET/read state separate from claim mutation where practical.

## 6. Required tests before activation

- Days 1–7 credit exactly 100–700 ZP and produce one ledger entry each.
- Day 8–30 distribution uses the approved 35/34/30/1 basis-point buckets.
- Agent outcome creates exactly one 24-hour entitlement and is not silently converted into a paid rental.
- A missed UTC day resets to Day 1.
- Day 30 followed by the next eligible day starts a new Day 1 cycle.
- Same-day duplicate and concurrent claims grant once only and return the original outcome.
- Client-supplied player ID, date, streak day, amount, reward type, or odds are ignored/rejected.
- Failed currency or entitlement write rolls back the claim and streak-state update.
- Direct anon/authenticated writes and RPC execution are denied.
- Transaction history shows ZP credits; ZAP history is added only through the trusted ZAP ledger integration.

## 7. Decisions/prerequisites still open

These are not invented by this specification:
1. The 10–20 whole-ZAP amount is uniformly selected across the 11 integer values; each amount has equal probability. This is separate from the Premium Mystery Box's 10% prize of 1–10 whole ZAP.
2. Standard Box excludes ZAP. Premium Box has a 10% chance to award 1–10 whole ZAP. Free Agent 1 remains exclusive to the 1% Daily Streak outcome. A Fragment reward is available in Premium Boxes only, with a 10% prize chance. It is a 2× multiplier on the player's current Fragment Mining rate for six hours from activation. Standard Boxes do not contain this boost. It is not a fixed fragment amount; the extra mining output can contribute toward both unlocking new fragments and repairing damaged fragments. It follows the same no-stacking/no-extension rule as the approved boost. Both Standard and Premium Boxes may award one of ten ZP prizes: 100, 200, 300, 400, 500, 600, 700, 800, 900, or 1,000 ZP. The approved Premium Box distribution is:

| Premium Box prize | Probability |
|---|---:|
| 100 ZP | 2% |
| 200 ZP | 3% |
| 300 ZP | 4% |
| 400 ZP | 5% |
| 500 ZP | 6% |
| 600 ZP | 8% |
| 700 ZP | 10% |
| 800 ZP | 12% |
| 900 ZP | 14% |
| 1,000 ZP | 16% |
| 1–10 whole ZAP | 10% |
| 2× Fragment Mining boost for 6 hours from activation | 10% |
| **Total** | **100%** |

The ZP prize probabilities total 80%. The ZP prize average, conditional on receiving a ZP prize, is 755 ZP. Premium Box ZP probabilities intentionally favor larger prizes.

The approved Standard Box distribution is:

| Standard Box prize | Probability |
|---|---:|
| 100 ZP | 20% |
| 200 ZP | 18% |
| 300 ZP | 15% |
| 400 ZP | 12% |
| 500 ZP | 10% |
| 600 ZP | 8% |
| 700 ZP | 6% |
| 800 ZP | 5% |
| 900 ZP | 3% |
| 1,000 ZP | 3% |
| **Total** | **100%** |

Standard excludes ZAP and the Fragment Mining boost. It has an 11% chance of an 800–1,000 ZP prize, compared with 42% for Premium. This makes larger ZP rewards materially more likely in Premium Boxes. Tier selection remains 80% Standard / 20% Premium when a Daily Streak draw awards a box.
3. Boost rules are approved: 2× Fragment Mining for 6 hours from activation; no stacking and no extension of an active boost.
4. Agent 1 is the approved free mining-agent type. Starting the 24-hour clock on activation is recommended, pending confirmation.
5. ZAP wallet/ledger are now present in the Preview schema from the Mystery Box migration and are reused by the Daily Streak claim.
6. Boost, box, and temporary Agent 1 rewards use the private entitlement model. Activation and the corresponding live mining/agent effects remain separate integration work.
7. The ad provider will be supplied later; design an ad reward slot, but do not integrate a provider until selected.

Historical note: this specification began as a design-only document. Subsequent Preview migrations and deployments are recorded in the Stage 1–8 audit tracker; Production remains untouched.


## 8. Current source implementation notes

The applied Preview migration `20261114134618_trusted_daily_streak_rewards.sql` creates private UTC streak state and immutable claim records, extends reward entitlements with a Daily Streak Agent 1 type, and provides service-role-only claim/state RPCs. The corrective migration `20261117161031_correct_daily_streak_zap_reward_range.sql` changes the Days 8–30 ZAP draw to uniform 10–20 whole ZAP. The claim RPC uses a row lock to serialize claims, applies ZP/ZAP credits and ledgers atomically, and calls the idempotent Mystery Box grant RPC for box outcomes. Boost and Agent 1 are issued as activation entitlements with six-hour and 24-hour durations respectively.

The `gameplay-actions` Edge Function source exposes `get_daily_streak_state` and `claim_daily_streak`, deriving the player ID from the verified Supabase session. The Stage 6 Streaks screen source calls these actions and refreshes verified ZP after ZP rewards.

`gameplay-actions` v8 is deployed and its source matches the Preview branch. The Daily Streak UI source is committed and passed the CI build, but the Vercel Preview deployment is behind the latest branch. No live player streak claim was run during this audit. The 2× boost mining effect and temporary Agent 1 runtime activation are not claimed to be live until their activation integrations are implemented and verified.


### Runtime integration update — 2026-11-17
The free Agent 1 entitlement is displayed as Free Alpha Miner in the player UI and maps to the configured Alpha Miner rate of 0.1 ZP/second. Preview migration 20261117194303_accrue_free_alpha_miner_reward_zp.sql now accrues that entitlement into verified ZP through a separate private, idempotent accrual ledger. It remains separate from paid rental records. A controlled test entitlement is still required before Stage 6 can be signed off.


## Production reward update — 2026-12-13

This production rule supersedes the earlier Days 8–30 mixed reward pool and 10–20 ZAP proposal above:

- Days 1–7 remain unchanged: 100, 200, 300, 400, 500, 600, and 700 ZP respectively.
- Every successful consecutive daily claim on Days 8–30 awards a uniformly random whole-number amount from 1 through 10 ZAP.
- No boost, Mystery Box, or temporary Agent 1 outcomes are drawn by the Daily Streak claim from Day 8 onward.
- The draw uses server-side cryptographic randomness with rejection sampling to avoid modulo bias.
- Claim, ZAP wallet update, ZAP ledger entry, and streak-state update are committed atomically.
- Existing per-player UTC-day uniqueness and service-role-only RPC permissions remain in force.
- Production database migration: `daily_streak_days_8_to_30_random_zap_1_to_10`.
- Production UI commit: `64f647d3a82f2ddd428d8868ee758ee036db246f`.
