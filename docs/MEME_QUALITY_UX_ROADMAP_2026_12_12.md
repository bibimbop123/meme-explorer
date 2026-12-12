# Meme Quality & User Experience Roadmap — December 12, 2026

Derived from the Dec 12, 2026 critique of meme quality and the user meme
experience (code read of `data/subreddits.yml`,
`lib/helpers/reddit_media_helpers.rb`, `lib/services/meme_pool_manager.rb`,
`views/random.erb`, `views/index.erb`). It follows the ROADMAP.md thesis:
the product's monopoly is *picking the next meme for this exact person,
right now* — which is exactly why the quality of what gets picked is the
highest-leverage surface. Sequencing: **wrong-content bugs outrank taste
work, and taste work outranks polish**, matching the Linus Audit Roadmap's
precedence rule.

Each item names the evidence (file:line at time of writing) so future
sessions can verify the claim still matches the code before acting on it.

**Status (Dec 12, 2026, round 3 — complete):** all 15 items shipped across
three rounds — see CHANGELOG.md Unreleased. Full suite green: 1478 examples,
0 failures; frontend 187/187. Item 9 shipped as a dependency-free variant
(post-id + normalized-title dedup); full perceptual hashing remains a
documented follow-up requiring an image-decode dependency. Post-deploy:
watch the measurement plan below — especially `broken_images_count`
(item 10), median meme age (item 11), like/save rates (item 13), and
humor-tier content mix (item 7).

---

## Phase 0 — Safety & correctness gates (ship first; wrong answers outrank everything)

**Goal: nothing unsafe, broken, or mislabeled can enter the pool.**

1. **Add a real NSFW/moderation gate.**
   Evidence: `post_data["over_18"]` is never checked anywhere; the only
   `nsfw` handling is excluding the thumbnail placeholder string
   (`lib/helpers/reddit_media_helpers.rb:145`). Meanwhile we source from
   `WTF`, `cursedimages`, `PublicFreakout`, `ANormalDayInRussia`, `HolUp`.
   - Reject `over_18 == true` posts in `fetch_reddit_memes` and in
     `basic_candidate_valid?` (so both the fetch path and the pool path gate).
   - Reject `post_data["spoiler"]` and quarantined subs as well.
   - Acceptance: a fixture post with `over_18: true` fails validation;
     spec coverage in `spec/` for both gates.

2. **Make the quality filter actually exist.**
   Evidence: `quality_filter` checks `defined?(QualityPipelineService)`
   (`lib/services/meme_pool_manager.rb:680`) but that constant is defined
   nowhere — `pipeline_enabled` is permanently false and every
   structurally-valid post passes. The code comments already admit this is
   "not moderation or humor scoring."
   - Either implement `QualityPipelineService.passes_all_gates?` with the
     Phase 0/1 gates below, or delete the dead branch and inline the gates
     into `quality_filter`. Don't leave a third, half-wired state.
   - Minimum gates: valid renderable URL (exists), `over_18` rejection
     (item 1), minimum resolution from `preview.images` (e.g. width ≥ 300),
     per-subreddit relative score floor (Phase 1, item 8).
   - Acceptance: pool-refresh logs show `pipeline_enabled: true` and a
     nonzero `optional_rejected` count on a real fetch.

3. **Fix video/image misclassification.**
   Evidence: `is_video` posts are skipped
   (`reddit_media_helpers.rb:57`) but `.gifv`/`.mp4` URLs pass the image
   regex (~line 99), leaking videos into the image pipeline and relying on
   frontend fallback chains.
   - Either reject `gifv/mp4` in `extract_image_url`, or promote them to a
     first-class `media_type == 'video'` path with a real renderer. Pick
     one; today's in-between state is the bug farm.
   - Acceptance: no meme in the pool has an image-typed record pointing at
     `gifv/mp4`, OR videos render without the fallback chain in a browser
     test.

4. **Fix the "bootstrap skips validation" footgun.**
   Evidence: "SKIP quality filter on bootstrap for speed (basic validation
   only)" (`meme_pool_manager.rb:407`) — the first pool a user sees after
   cold start is the least vetted.
   - Apply the Phase 0 gates (cheap, no network probes) to the bootstrap
     path too; keep skipping only anything genuinely expensive.
   - Acceptance: bootstrap-rejected count appears in logs and is > 0 on a
     fixture containing an `over_18` post.

---

## Phase 1 — Content supply hygiene (meme feed should contain memes)

**Goal: the 300-sub universe is deduped, alive, and actually memes.**

5. **Dedupe `data/subreddits.yml` case-insensitively across all tiers.**
   Evidence: `AdviceAnimals` twice in tier_1; `comedyheaven`/`ComedyHeaven`,
   `okbuddyretard`/`OkBuddyRetard`, `hmmm`, `DiWHY`, `Eyebleach`, `aww`,
   `anormaldayinrussia`/`ANormalDayInRussia` in multiple tiers. Since
   sampling double-weights duplicates, these subs are silently
   overrepresented and waste fetch slots.
   - Add a `spec` that loads the YAML and asserts uniqueness per tier and
     across tiers (downcased).

6. **Remove dead/declining/archived subs.**
   Evidence: `thanosdidnothingwrong` has been locked since 2018 —
   `top?t=week` returns nearly nothing; `trolling`, `ExpandDong`,
   `PartyParrot`, `AdviceAnimals` are stale.
   - Prune, and extend `audit_subreddits.rb` to flag subs returning < N
     posts in the last week; run it in the pool maintenance worker and log.

7. **Split non-meme content into labeled feeds.**
   Evidence: tier 3–5 contain `coding`, `badcode`, `FoodPorn`,
   `interestingasfuck`, `Damnthatsinteresting`, `cats`, `dogs`, `corgi`,
   `PublicFreakout`, `JusticeServed` — photos/gifs/clips, not memes.
   Users liking a corgi pic teach the personalization model they like
   r/corgi, diluting meme recommendations (taxonomy/model mismatch).
   - Re-tag these in the YAML (e.g. `cute`, `interesting` categories) and
     either gate them out of the default meme pools or expose them as
     opt-in categories in discovery controls.
   - Acceptance: `random` pool memes come only from humor-tagged tiers;
     preference boosting only records humor-tier subreddits by default.

8. **Make "trending" mean something.**
   Evidence: `likes >= 50 || upvote_ratio >= 0.8`
   (`meme_pool_manager.rb:727`) classifies nearly every `top?t=week` post
   from a large sub as trending — trending pool ≈ entire pool.
   - Replace with per-subreddit relative ranking (top decile by score
     within the fetched batch) and/or score-per-hour velocity; add
     ingestion-time decay so the README's "time decay" claim is true at
     the pool level, not just at query time.
   - Acceptance: trending pool is meaningfully smaller than the full pool
     on a real fetch; benchmark logged.

---

## Phase 2 — Freshness, repetition & trust (the core loop feels alive)

9. **Repost detection beyond exact-URL dedup.**
   Evidence: dedup is `uniq { |m| m['url'] }` only; the same meme
   re-uploaded to a different CDN URL re-enters the pool.
   - Add perceptual-hash (dHash/pHash) dedup at ingestion for images, with
     a similarity threshold; store hashes beside pool entries.
   - Acceptance: fixture pair of same-image-different-URL dedupes to one.

10. **Verify availability at ingestion, not at the user's eyeballs.**
    Evidence: validation is URL-*shape* only; broken-image memes enter the
    pool between refreshes and the user becomes the availability probe
    (`broken_images_count` exists as a metric — close the loop).
    - Sampled HEAD checks during pool maintenance (bounded, concurrent,
      respect Reddit CDN rate limits); retire failures immediately and
      feed the count into `broken_images_count` attribution.
    - Acceptance: broken-image impressions per 1k views trends down in
      `/metrics` after this ships.

11. **Rotate fetch windows for freshness.**
    Evidence: every fetch is `top.json?t=week`
    (`reddit_media_helpers.rb:38`) — the pool churns slowly and the
    "fresh" tier is a week old by construction.
    - Mix `t=day` / `t=week` / `rising` fetches per tier; weight tier_1
      toward `day`.

---

## Phase 3 — Viewer & engagement UX (the moment of the joke)

12. **Rebalance ad placement off the primary viewer flanks.**
    Evidence: left/right ad columns plus anchor ad plus sponsor slot
    surround the meme in `views/random.erb:28-54,67-68`. The core
    interaction competes with ads at the exact moment of the joke.
    - Keep monetization below the fold on the viewer; measure viewability
      and session length before/after (measure-gated, per the Linus
      roadmap's performance discipline).

13. **Promote like/save to parity with Next.**
    Evidence: "Next meme" dominates the chrome
    (`views/random.erb:4-7`); like/save live in a lower controls partial.
    The loop is optimized for consumption, but like/save are the signals
    personalization (and the product thesis) runs on.
    - Put like/save buttons in the top nav row beside Next, with keyboard
      shortcuts (documented in the button titles like Space/arrows are).
    - Acceptance: like_rate and save_rate in `/metrics` improve on an A/B
      or sequential before/after measurement.

14. **Delete `views/index.erb`.**
    Evidence: self-admitted dead code (its own comment block, lines 12-18)
    still shipping hover-tilt CSS and a click handler for a page that never
    renders. Corpse deletion, per the Linus roadmap.

15. **Surface "why this meme" lightly.**
    Personalization is the monopoly; make it visible. A one-line
    "from r/dankmemes · because you liked r/HistoryMemes" affordance in
    the metadata partial builds trust in the picker and gives users a
    correction path ("less of this") that writes back to preferences.
    - Acceptance: preference-reset and "less of this" actions measurable
      in `meme_activity_log`.



---

## Measurement plan (gates, not vibes)

- **Quality:** `broken_images_count` per 1k impressions ↓; NSFW
  rejections logged & alerting; pool rejection-rate dashboard at
  `/metrics` (already has the plumbing).
- **Freshness:** median age of served meme (from `created_utc`) ↓;
  repeat-impression rate per user ↓ (Redis viewing history already
  tracks this).
- **Engagement:** like_rate, save_rate, session length (memes/session),
  and `RetentionService.engagement_funnel` 7-day return — before/after
  each phase, logged in CHANGELOG.md with the numbers.
- **Content mix:** % of served memes from humor-tagged tiers (target
  ≥ 95% for the default feed after Phase 1).

## Explicit non-goals (per the Thiel test)

- No new content sources (TikTok/IG scraping) until Reddit supply is
  clean — more supply of unvetted content makes every metric above worse.
- No gamification/battle-mode revival — removed from the boot path once
  already; they don't strengthen the one decision that matters.
- No "more memes per page" gallery-first redesign — the single-meme
  viewer with keyboard nav and `aria-live` status is the product's best
  surface; invest in what it shows, not in competing with Reddit's scroll.
