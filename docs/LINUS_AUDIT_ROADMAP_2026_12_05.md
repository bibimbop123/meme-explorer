# Engineering Roadmap — December 5, 2026 Code Audit

**STATUS (Dec 5, 2026, end of day):** ✅ Phase 1 shipped (`390b208`),
✅ Phase 2 shipped (`28666fb`), ⏳ Phase 3 awaits production readings
(measure-gated by design — see CHANGELOG.md Unreleased), ✅ Phase 4
shipped (`99eb2a6` — 4.2 resolved by deletion: `ALL_POPULAR_SUBS` had
zero callers; 4.1 codified as a CONTRIBUTING.md style rule). Full suite
at every step: 1439 examples, 0 failures.

**Source:** full read of the hot paths (`app.rb`, `config.ru`, `db/setup.rb`,
`redis_service.rb`, `routes/random_meme.rb`, `simple_meme_selector.rb`,
CSRF/session middleware) on commit `f0c712d`.

**Governing principles (the "Linus test"):**

1. **Fix real bugs first.** A wrong answer is worse than a crash; a crash is
   worse than a slow answer; slowness is worse than ugly code. Priorities
   below follow that order, not what's fun to rewrite.
2. **Don't break userspace.** Every change ships behind the existing test
   suite (1436 examples, 0 failures at audit time) plus new specs for the
   changed behavior. No "big rewrite" of working code — ever.
3. **The best code is no code.** Deleting a dead branch beats commenting it.
   Every item that removes lines is higher value than one that adds them.
4. **Measure, then optimize.** No performance work without a number from a
   live instrument (`/metrics`, `Server-Timing` header) proving the cost is
   real. Guessing is how the pool-fallback-chain item stayed open for months.
5. **Small, independently-revertible commits.** Each phase below is one
   commit. If a phase breaks production, revert that commit, not the week.

---

## Phase 1 — Real bugs (wrong answers and information leaks)

*The worst bug class: code that silently returns the wrong thing.*

### 1.1 Fix the `DB.last_insert_row_id` race condition
- **Bug:** the no-arg legacy form runs `SELECT lastval()` on a *different*
  pooled connection than the INSERT. `lastval()` is per-session in
  PostgreSQL — under concurrency this raises `PG::Error` or returns another
  sequence's value. Silent wrong answers.
- **Fix:** delete the no-arg form. Convert remaining callers
  (`spec/routes/memes_spec.rb`, `spec/routes/metrics_routes_spec.rb` — the
  lib/ callers already use the correct `sql + RETURNING id` form) to the
  `sql` form. Add a spec asserting concurrent inserts get distinct, correct
  ids.
- **Files:** `db/setup.rb`, two spec files.
- **Done when:** no caller can reach `SELECT lastval()`; suite green.

### 1.2 Stop leaking internals in `/similar.json`'s 500 response
- **Bug:** `halt 500, { error: ..., message: e.message }` — PG error messages
  contain SQL text and schema names. Ships the schema to anyone who asks.
- **Fix:** log `e.message` (already done via AppLogger), return only
  `{ error: "Internal server error" }`. One line.
- **Files:** `routes/random_meme.rb`.
- **Done when:** a forced 500 returns no `message` key; spec added.

### 1.3 Fix the request-duration metric that measures nothing
- **Bug:** `app.rb` after-hook uses `Time.now.to_i - @start_time.to_i` —
  second resolution — then multiplies by 1000 and calls it milliseconds.
  `METRICS[:total_duration_ms]` is garbage (always a multiple of 1000).
- **Fix:** `Process.clock_gettime(Process::CLOCK_MONOTONIC)` at both ends —
  the same pattern `/random.json`'s `Server-Timing` header already uses
  correctly. Or, honestly evaluate: if nothing reads `METRICS`, delete it
  (principle 3). Decision: fix it only if a consumer exists (grep first).
- **Files:** `app.rb`, possibly `routes/metrics_routes.rb` consumers.
- **Done when:** reported average duration is sub-second-granularity real,
  or the metric is gone.

---

## Phase 2 — Delete the corpses (code that runs or misleads)

*One commit. Pure deletion. Suite must stay green with zero test changes —
that's the proof the code was dead.*

### 2.1 Remove the per-request gamification corpse
`app.rb:295-305` — a `begin/rescue` around `@streak_data = nil;
@user_level = nil` running on every request, rescuing exceptions that
cannot occur. Also delete `@seen_memes = []` (assigned, never read).
Check `streak_data`/`user_level` aren't read by any view first (grep
`views/`); if they are, delete those reads too.

### 2.2 Remove `config.ru`'s permanently-dead Sidekiq startup branch
`MemePoolRefreshWorker` exists only in `app/workers/archived/unused-2026/`,
so the `defined?` guard is always false. Delete the branch; keep the
`MemePoolManager.get_pool` warm path. Replace `puts` with `AppLogger`
while there.

### 2.3 Remove the `INSERT OR REPLACE` SQL translation
Zero callers (grep confirms; only `vendor/` matches). And it's wrong
anyway — PostgreSQL requires a conflict target for `ON CONFLICT DO
UPDATE`, which this doesn't generate. Delete `had_or_replace` and
`append_on_conflict_do_update` from `db/setup.rb`. Keep `INSERT OR
IGNORE` (correct and used).

### 2.4 Fix the doc lies
- `app.rb:207` comment says sessions are `Rack::Session::Cookie`; reality
  is `Rack::Session::Redis` in `config.ru`. Comments that lie are worse
  than no comments — the next reader will "fix" session config based on
  it and break auth.
- Sweep for other comments referencing removed systems (gamification,
  A/B testing) in files touched this phase only — no repo-wide comment
  archaeology project.

---

## Phase 3 — Measure-driven performance (only with numbers)

*Gate: nothing in this phase starts without a production reading.*

### 3.1 Read `Server-Timing` in production for one week
`/random.json` already emits per-stage timings (`pool_lookup`,
`selection_work`, `history_write`, `likes_lookup`, `impression_issue`,
`serialization`). Collect a week of p50/p95 per stage after the
`broken_urls_set` memoization deploy (`f0c712d`). Expected: `selection`
p95 drops from 142ms. If it doesn't, the memoization isn't the cost and
the remaining suspects are the Redis seen-history round-trips.

### 3.2 Batch the engagement lookups — IF 3.1 shows they're the cost
`viewer_engagement_state` does up to 3 sequential queries per serve
(`user_liked?`, `user_saved?`, `get_meme_likes`). If `likes_lookup` +
`impression_issue` dominate `Server-Timing`, combine into one query or
parallelize via the existing pipelining pattern. Implement only what the
numbers indict.

### 3.3 Re-check `SelectionBenchmark` after deploy
Close the loop on `f0c712d`: `selection.p95_ms` before/after. If <20%
improvement, revert-or-keep decision with the number written down in
`CHANGELOG.md`, not guessed.

---

## Phase 4 — Taste items (do not start before Phases 1-2 ship)

### 4.1 Stop feeding the SQL translation layer
`DBWrapper.translate_sql` is a 100-line SQLite-compat shim scanned on
every query. It works and is tested — **do not rewrite it**. Instead:
all *new* SQL gets written with native `$1` placeholders directly
(enforced by code review, not tooling). The layer dies by attrition,
which is the only safe way compatibility layers die.

### 4.2 Decide what `ALL_POPULAR_SUBS` is for
`app.rb:183` samples 50 subreddits once at boot and freezes them for the
process lifetime — random per boot, constant per run. Either that
randomness is a feature (then it belongs in the selection algorithm,
rotating per-request) or it isn't (then make it deterministic). Check
callers; pick one; document the choice.

---

## Explicitly NOT on this roadmap

- **Rewriting `DBWrapper`** — it works, it's tested, rewrites of working
  infrastructure are how projects die. Attrition (4.1), not revolution.
- **Multi-worker/horizontal scaling** — prod traffic is 43 visitors/month.
  The single-worker in-process design is correct *at this scale*. Revisit
  when `/metrics` says otherwise, not before.
- **New features** — engineering metrics (selection p50 49ms, zero failing
  specs, personalization fully wired) say the product works; the
  bottleneck is distribution (43 monthly visitors), which code cannot fix.
- **The retention numbers** — n=4 account-days. Instrumentation is live;
  come back when there's a sample size.

## Tracking

Each phase = one commit referencing this doc, with the phase's "Done when"
criteria pasted into the commit message. Update `ROADMAP.md`'s progress
log per phase, per this repo's own "fix the claim or fix the code in the
same commit" rule.
