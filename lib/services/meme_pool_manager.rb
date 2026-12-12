# Meme Pool Manager - Phase 2
# Intelligent 5,000-meme pool management with tier-based distribution
# Created: June 3, 2026

require 'concurrent'
require_relative 'reddit_fetcher_service'
# require_relative 'turbocharged_reddit_fetcher'  # Deleted during service cleanup - use reddit_fetcher_service instead
require_relative 'quality_pipeline_service'
require_relative 'redis_service'
require_relative '../security/media_url'
require 'yaml'
require 'digest'

class MemePoolManager
  TARGET_POOL_SIZE = 5000
  MIN_POOL_SIZE = 1000
  BOOTSTRAP_COOLDOWN_KEY = "meme_pool:bootstrap_cooldown"
  BOOTSTRAP_COOLDOWN_TTL = 300 # 5 minutes - avoid hammering Reddit while rate-limited
  MAINTENANCE_LOCK_KEY = 'lock:meme_pool:maintenance'
  # A full batch can issue 250 sequential requests, each with a 15s timeout.
  # Bound the lease, but leave room for fetch throttling and publication.
  MAINTENANCE_LOCK_TTL = 7200
  BOOTSTRAP_LOCK_KEY = "lock:meme_pool:bootstrap"

  # BUG FIX (Aug 25, 2026, round 6): The entire pool architecture above
  # (get_current_pool, store_in_pool, the bootstrap lock/cooldown) is built
  # entirely on Redis. RedisService.acquire_lock/get/set/delete all
  # early-return a default value whenever redis_available? is false - so
  # when Redis is genuinely unreachable (confirmed via /health showing
  # "redis: available: false"), RedisService.acquire_lock(BOOTSTRAP_LOCK_KEY)
  # ALWAYS returns false. That means no request could ever become "the"
  # bootstrapper, no background bootstrap thread was ever spawned, and the
  # app was permanently stuck serving only the 10-meme local fallback pool
  # with zero visible errors (the log message "Another request is
  # bootstrapping" was misleading - nobody was actually bootstrapping).
  #
  # Fix: keep an in-process (thread-safe) fallback lock/pool so bootstrap
  # can still happen entirely within a single Puma worker's memory even
  # when Redis is completely down. This is a degraded mode (each worker
  # process bootstraps and caches its own copy rather than sharing one
  # pool via Redis), but it means real Reddit content can still load
  # instead of being permanently stuck on local placeholders.
  @in_process_pool = []
  @in_process_bootstrap_mutex = Mutex.new
  @in_process_bootstrapping = false
  @in_process_cooldown_until = nil

  class << self
    attr_accessor :in_process_pool

    def in_process_pool_available?
      @in_process_bootstrap_mutex.synchronize { !@in_process_pool.empty? }
    end

    def in_process_cooling_down?
      @in_process_bootstrap_mutex.synchronize do
        !!(@in_process_cooldown_until && Time.now < @in_process_cooldown_until)
      end
    end

    # Returns true if this call became the bootstrapper (caller must ensure
    # `finish_in_process_bootstrap!` runs afterwards, even on error).
    def try_start_in_process_bootstrap!
      @in_process_bootstrap_mutex.synchronize do
        return false if @in_process_bootstrapping
        @in_process_bootstrapping = true
        true
      end
    end

    def finish_in_process_bootstrap!(memes: nil, cooldown_ttl: nil)
      @in_process_bootstrap_mutex.synchronize do
        @in_process_pool = memes if memes
        @in_process_cooldown_until = Time.now + cooldown_ttl if cooldown_ttl
        @in_process_bootstrapping = false
      end
    end

    # Test/ops helper to reset state between specs or after manual recovery.
    def reset_in_process_state!
      @in_process_bootstrap_mutex.synchronize do
        @in_process_pool = []
        @in_process_bootstrapping = false
        @in_process_cooldown_until = nil
      end
    end
  end
  # BUG FIX (Aug 25, 2026): this was 45s, but the on-demand bootstrap fetched
  # from up to 80 subreddits sequentially with a 1s throttle between each
  # (see RedditFetcherService::THROTTLE_DELAY) - realistically 80-120+
  # seconds. The lock kept expiring mid-fetch (Redis EX doesn't know the code
  # is still running), letting new requests acquire it and start a SECOND
  # concurrent bootstrap - recreating the exact stampede this lock exists to
  # prevent. Combined with BOOTSTRAP_WAIT_RETRIES/INTERVAL below being far
  # too short to ever catch a ~100s bootstrap, EVERY request always timed
  # out and fell back to the 10-meme local pool, even when Reddit was fully
  # responsive. Fixed by (a) shrinking the on-demand bootstrap's subreddit
  # count (see BOOTSTRAP_QUICK_TIER_LIMITS below) so it can realistically
  # finish within a web request, and (b) raising this TTL to a safe margin
  # above that new expected duration.
  # BUG FIX (Aug 25, 2026, round 2): 30s was still nowhere near enough.
  # bootstrap_pool makes up to 15 sequential Reddit requests (3 for the
  # rate-limit probe + 12 for the real fetch), each with up to a 15s
  # HTTP timeout plus a throttle sleep between requests - worst case
  # ~240s, and even a "normal" case with real-world latency (especially
  # on a shared/throttled Render free-tier CPU) routinely exceeds 30s.
  # When the lock expired mid-fetch, a brand-new request would see no
  # lock, acquire it, and spawn ANOTHER overlapping background bootstrap
  # thread - multiple concurrent threads hammering Reddit's OAuth +
  # subreddit endpoints at once, none of them ever finishing cleanly,
  # recreating the exact thundering-herd this lock exists to prevent.
  # Production logs showed this exact symptom: an endless stream of
  # "Another request is bootstrapping..." with no bootstrap ever actually
  # completing. Raised to a generous ceiling; bootstrap_pool also no
  # longer pays for two separate OAuth round-trips (see create_fetcher
  # reuse below), which was needlessly adding to the real duration.
  BOOTSTRAP_LOCK_TTL = 120 # seconds - real safety margin for worst-case sequential fetch time
  # UX FIX (Aug 25, 2026): This used to be 15 retries x 1.0s (a full 15s of
  # blocked wait per follower request). Since bootstrap realistically takes
  # 15-30s, EVERY follower request always burned its full wait budget before
  # timing out and falling back anyway - production logs showed every single
  # page load taking ~15.1s, and with a fixed 32-thread Puma pool that's
  # enough concurrent 15s-blocked requests to exhaust all worker threads
  # under even light traffic. Waiting at all trades a guaranteed-fast local
  # fallback for a coin flip on catching someone else's in-flight fetch, and
  # for an already-instant local fallback that trade is never worth it.
  # Now we do one cheap immediate re-check and bail straight to the fast
  # local fallback if the pool still isn't there - the bootstrapping
  # request's fetch keeps running in the background regardless and will
  # populate Redis for the *next* request.
  BOOTSTRAP_WAIT_RETRIES = 1 # a single quick re-check, not a long blocking poll
  BOOTSTRAP_WAIT_INTERVAL = 0.2 # seconds - just enough to catch an already-almost-done bootstrap

  # Subreddit counts per tier for the on-demand (synchronous, request-time)
  # bootstrap - deliberately much smaller than the full pool build performed
  # by the scheduled MemePoolMaintenanceWorker, so it can complete within a
  # reasonable web request timeout (~12 subreddits x 1s throttle + the
  # 3-subreddit fail-fast test ≈ 15s worst case) instead of blocking on 80
  # sequential Reddit requests (~100s).
  BOOTSTRAP_QUICK_TIER_LIMITS = { tier_1: 5, tier_2: 3, tier_3: 2, tier_4: 1, tier_5: 1 }.freeze
  
  # Tier distribution for balanced variety
  # Dec 12, 2026 taste rebalance ("still boring"): tier_1 was 60% of the pool
  # and dominated by generic big subs - the feed was statistically guaranteed
  # to feel samey. Shifted weight toward viral (tier_2) and niche (tier_3).
  TIER_DISTRIBUTION = {
    tier_1: 0.45,  # 2,250 memes - Distinctive Humor (was Peak Humor, 60%)
    tier_2: 0.30,  # 1,500 memes - Viral Humor (was 20%)
    tier_3: 0.15,  # 750 memes - Specific Niches (was 10%)
    tier_4: 0.05,  # 250 memes - Visual Comedy
    tier_5: 0.05   # 250 memes - Wholesome
  }.freeze
  
  class << self
    # Main entry point - maintains pool at target size
    def maintain_pool!
      AppLogger.info("🔄 [PoolManager] Starting pool maintenance...")

      # Respect the same rate-limit cooldown used by bootstrap_pool. This runs
      # on a schedule (every 5 min), so if Reddit was confirmed rate-limited
      # very recently there's no point re-attempting a large fetch yet.
      if RedisService.get(BOOTSTRAP_COOLDOWN_KEY)
        AppLogger.warn("⏳ [PoolManager] Maintenance skipped - still cooling down after recent rate limit")
        return { success: false, error: "Cooling down after recent rate limit", pool_size: get_pool_size }
      end

      maintenance_token = RedisService.acquire_lock(MAINTENANCE_LOCK_KEY, ttl: MAINTENANCE_LOCK_TTL)
      unless maintenance_token
        return { success: false, error: 'Maintenance already running or Redis unavailable', pool_size: get_pool_size }
      end

      # Cooldown may have been set while this job was acquiring the lease.
      if RedisService.get(BOOTSTRAP_COOLDOWN_KEY)
        return { success: false, error: 'Cooling down after recent rate limit', pool_size: get_pool_size }
      end

      current_size = get_pool_size

      # Retire broken-image URLs before deciding what to fetch, so dead
      # inventory counts against the refill need (Meme Quality Roadmap
      # Phase 2, item 10). Bounded: sampled, threaded, short timeouts.
      probe_pool_availability!
      current_size = get_pool_size

      outcome = if current_size < MIN_POOL_SIZE
        AppLogger.warn("⚠️  [PoolManager] Pool below minimum (#{current_size} < #{MIN_POOL_SIZE})")
        fetch_batch(size: 1000, priority: :high)
      elsif current_size < TARGET_POOL_SIZE
        needed = TARGET_POOL_SIZE - current_size
        AppLogger.info("📊 [PoolManager] Pool at #{current_size}/#{TARGET_POOL_SIZE}, fetching #{needed} memes")
        fetch_batch(size: needed)
      else
        AppLogger.info("✅ [PoolManager] Pool at target size (#{current_size}), replacing stale content")
        replace_stale(percentage: 0.2)
      end
      
      final_size = get_pool_size
      AppLogger.info("[PoolManager] Maintenance finished: #{final_size} memes in pool")
      published = outcome[:stored].to_i > 0 || outcome[:replaced].to_i > 0
      success = published && !outcome[:error]
      result = { success: !!success, pool_size: final_size }
      result[:error] = outcome[:error] || 'No inventory publication or replacement confirmed' unless success
      result
    rescue => e
      log_error("Pool maintenance error", e)
      { success: false, error: e.message }
    ensure
      RedisService.release_lock(MAINTENANCE_LOCK_KEY, maintenance_token) if maintenance_token
    end
    
    # Get current pool (main entry point for app.rb)
    def get_pool
      pool = get_current_pool
      size = pool.size
      
      # If pool exists, return it
      if size > 0
        return {
          success: true,
          memes: pool,
          pool_size: size,
          error: nil
        }
      end

      # BUG FIX (Aug 25, 2026, round 6): if Redis is genuinely unreachable,
      # every RedisService call below (acquire_lock/get/set/delete) would
      # otherwise silently no-op, meaning acquire_lock ALWAYS returns false
      # and no request could ever become the bootstrapper - the app stays
      # permanently stuck on the 10-meme local fallback with zero errors.
      # When Redis is down, fall through entirely to an in-process (single
      # worker memory) bootstrap/lock/pool instead, so real Reddit content
      # can still load in degraded mode.
      unless RedisService.redis_available?
        return get_pool_via_in_process_fallback
      end
      
      # Pool empty - check cooldown before hammering Reddit again.
      # If we recently confirmed Reddit is rate-limiting us, skip straight to
      # local fallback instead of re-attempting bootstrap on every single request.
      if RedisService.get(BOOTSTRAP_COOLDOWN_KEY)
        AppLogger.warn("⏳ [PoolManager] Bootstrap cooling down (recent rate limit) - using local fallback")
        return {
          success: false,
          memes: [],
          pool_size: 0,
          error: "Bootstrap cooling down after recent rate limit"
        }
      end

      # Pool empty - try to become the single request that bootstraps it.
      # Without this lock, every concurrent request that sees an empty pool
      # independently launches its own ~30s Reddit fetch (a thundering herd),
      # each burning a full OAuth token + dozens of subreddit requests for
      # the same outcome. Only the request that acquires the lock actually
      # bootstraps; everyone else gets a quick single re-check and, if the
      # pool still isn't ready, falls straight back to the fast local pool
      # instead of blocking the request thread.
      lock_token = RedisService.acquire_lock(BOOTSTRAP_LOCK_KEY, ttl: BOOTSTRAP_LOCK_TTL)
      unless lock_token
        waited = wait_for_pool(BOOTSTRAP_WAIT_RETRIES, BOOTSTRAP_WAIT_INTERVAL)
        return waited if waited

        AppLogger.info("⏳ [PoolManager] Another request is bootstrapping - using local fallback for now")
        return {
          success: false,
          memes: [],
          pool_size: 0,
          error: "Bootstrap in progress - using local fallback"
        }
      end

      # UX FIX (Aug 25, 2026): Bootstrapping synchronously here used to make
      # the *first* unlucky visitor after a cold cache eat the entire 15-30s
      # Reddit fetch themselves, on top of every follower request separately
      # blocking on wait_for_pool above. Nobody should ever wait tens of
      # seconds for a page load. Instead, kick the real fetch off in a
      # background thread (same pattern already used for the config.ru
      # startup cache warm) and let this request return the fast local
      # fallback immediately - the pool will be populated in Redis for the
      # *next* request by the time the fetch finishes.
      Thread.new do
        Thread.current.name = 'meme-pool-bootstrap'
        Thread.current.abort_on_exception = false

        begin
          AppLogger.warn("⚠️  [PoolManager] Pool empty, bootstrapping with quick fetch (background)...")
          bootstrap_result = bootstrap_pool

          if bootstrap_result[:success]
            AppLogger.info("✅ [PoolManager] Background bootstrap complete: #{bootstrap_result[:size]} memes")
            # Trigger background expansion to 5K (non-blocking)
            trigger_background_expansion
          else
            AppLogger.error("⚠️  [PoolManager] Background bootstrap failed: #{bootstrap_result[:error]}")
          end
        rescue => e
          log_error("Background bootstrap error", e)
        ensure
          RedisService.release_lock(BOOTSTRAP_LOCK_KEY, lock_token)
        end
      end

      {
        success: false,
        memes: [],
        pool_size: 0,
        error: "Bootstrap started in background - using local fallback"
      }
    rescue => e
      log_error("Get pool error", e)
      { success: false, memes: [], pool_size: 0, error: e.message }
    end

    # Degraded-mode pool retrieval used only when Redis is confirmed
    # unreachable (see get_pool). Mirrors the same "one bootstrapper,
    # background thread, fast local fallback for everyone else" shape as
    # the Redis-backed path above, but coordinated entirely via in-process
    # memory (Mutex-protected class state) instead of Redis keys - this
    # pool is per-worker-process rather than shared across the fleet, but
    # it's the only way to ever load real Reddit content while Redis is
    # down instead of being permanently stuck on local placeholders.
    def get_pool_via_in_process_fallback
      if in_process_pool_available?
        pool = in_process_pool
        return { success: true, memes: pool, pool_size: pool.size, error: nil }
      end

      if in_process_cooling_down?
        AppLogger.warn("⏳ [PoolManager] In-process bootstrap cooling down (Redis unavailable, recent rate limit) - using local fallback")
        return { success: false, memes: [], pool_size: 0, error: "In-process bootstrap cooling down after recent rate limit" }
      end

      unless try_start_in_process_bootstrap!
        AppLogger.info("⏳ [PoolManager] Another in-process bootstrap already running (Redis unavailable) - using local fallback for now")
        return { success: false, memes: [], pool_size: 0, error: "In-process bootstrap in progress - using local fallback" }
      end

      Thread.new do
        Thread.current.name = 'meme-pool-bootstrap-in-process'
        Thread.current.abort_on_exception = false

        begin
          AppLogger.warn("⚠️  [PoolManager] Pool empty, bootstrapping in-process (Redis unavailable)...")
          bootstrap_result = bootstrap_pool

          if bootstrap_result[:success]
            AppLogger.info("✅ [PoolManager] In-process background bootstrap complete: #{bootstrap_result[:size]} memes")
            finish_in_process_bootstrap!(memes: bootstrap_result[:memes])
          else
            AppLogger.error("⚠️  [PoolManager] In-process background bootstrap failed: #{bootstrap_result[:error]}")
            finish_in_process_bootstrap!(cooldown_ttl: BOOTSTRAP_COOLDOWN_TTL)
          end
        rescue => e
          log_error("In-process background bootstrap error", e)
          finish_in_process_bootstrap!(cooldown_ttl: BOOTSTRAP_COOLDOWN_TTL)
        end
      end

      { success: false, memes: [], pool_size: 0, error: "In-process bootstrap started in background - using local fallback" }
    end
    
    # Bootstrap pool with quick 500-meme fetch (20-30 seconds)
    def bootstrap_pool
      AppLogger.info("🚀 [Bootstrap] Attempting bootstrap (will fail fast if rate-limited)...")

      # BUG FIX (Aug 25, 2026, round 2): create_fetcher was being called
      # TWICE per bootstrap - once for the rate-limit probe, once for the
      # real fetch - and each call performs its own full OAuth
      # client-credentials round-trip to Reddit. That's a second,
      # unnecessary network round-trip (plus a second short-lived token)
      # added to every single bootstrap, on top of already being tight
      # against BOOTSTRAP_LOCK_TTL. Create the fetcher once and reuse it
      # for both the probe and the real fetch.
      fetcher = create_fetcher

      # Probe a small batch before committing to a larger cold-start fetch.
      test_subs = load_tier_subreddits(:tier_1).first(3)
      test_memes = fetcher.fetch_memes(test_subs, limit: 5)

      # Empty usable output alone cannot diagnose a rate limit (auth, media
      # eligibility and successful empty listings can all produce zero results).
      if test_memes.empty?
        confirmed_limit = fetcher.respond_to?(:rate_limited?) && fetcher.rate_limited?
        error = confirmed_limit ? 'Reddit rate limited (429)' : 'Bootstrap probe returned no usable memes; cause unconfirmed'
        AppLogger.warn('[Bootstrap] Empty probe; applying protective cooldown', rate_limited: !!confirmed_limit)
        # Set cooldown so subsequent requests don't re-hammer Reddit (and re-request
        # OAuth tokens) until the cooldown expires. Without this, every incoming
        # request independently re-triggers bootstrap_pool, multiplying 429s.
        RedisService.set(BOOTSTRAP_COOLDOWN_KEY, "true", ttl: BOOTSTRAP_COOLDOWN_TTL)
        return { success: false, size: 0, memes: [], error: error }
      end

      AppLogger.info("🚀 [Bootstrap] Reddit responsive - proceeding with quick fetch...")

      # Quick, request-time-friendly fetch: a small number of subreddits per
      # tier so this can realistically finish inside a web request instead of
      # the ~80-subreddit / ~100s full build (that full build is handled by the
      # scheduled MemePoolMaintenanceWorker via fetch_batch/build_pool!, which
      # isn't time-constrained the way an inline request is).
      #
      # NOTE: tier_1's first 3 subreddits were already fetched above by the
      # rate-limit probe (test_subs) - skip re-fetching them here so we
      # don't hit the same 3 subreddits twice in one bootstrap.
      remaining_tier_limits = BOOTSTRAP_QUICK_TIER_LIMITS.merge(tier_1: BOOTSTRAP_QUICK_TIER_LIMITS[:tier_1] - test_subs.size)
      remaining_subs = remaining_tier_limits.flat_map do |tier, count|
        next [] if count <= 0
        subs = load_tier_subreddits(tier)
        subs = subs.drop(test_subs.size) if tier == :tier_1
        subs.first(count)
      end

      remaining_memes = remaining_subs.empty? ? [] : fetcher.fetch_memes(remaining_subs, limit: 20)
      memes = test_memes + remaining_memes

      # Dec 12, 2026 (Meme Quality Roadmap Phase 0): bootstrap previously
      # skipped the quality filter "for speed", making the cold-start pool the
      # least vetted. The gates in QualityPipelineService are cheap metadata
      # checks (no network), so bootstrap runs the full filter now.
      validated = dedupe_reposts(quality_filter(memes)).uniq { |m| m['url'] }
      # Maintenance/another bootstrap may have populated the pool while HTTP was
      # in flight. Retain its unique inventory rather than replace it with this
      # small cold-start batch. This read/merge is not concurrent-write fencing.
      current_pool = validated.empty? ? [] : get_current_pool
      inventory = validated.empty? ? [] : (validated + current_pool).uniq { |m| m['url'] }.take(TARGET_POOL_SIZE)
      stored = store_in_pool(inventory, expected_pool: current_pool)

      AppLogger.info("📊 [Bootstrap] Fetched: #{memes.size}, Validated: #{validated.size}, Stored: #{stored}")

      # Partial success must not clear a confirmed rate limit. Keep the usable
      # probe results while spacing out subsequent bootstrap/maintenance jobs.
      if fetcher.respond_to?(:rate_limited?) && fetcher.rate_limited?
        RedisService.set(BOOTSTRAP_COOLDOWN_KEY, 'true', ttl: BOOTSTRAP_COOLDOWN_TTL)
      elsif stored > 0
        RedisService.delete(BOOTSTRAP_COOLDOWN_KEY)
      end

      # BUG FIX (Aug 25, 2026, round 6): success used to be defined as
      # `stored > 0` - i.e. it depended on RedisService.set succeeding
      # inside store_in_pool. When Redis is genuinely unreachable,
      # RedisService.set always silently returns false, so `stored` was
      # always 0 EVEN WHEN we had genuinely fetched and validated real
      # memes from Reddit - bootstrap_pool always reported failure despite
      # having good data in `validated`, and callers like
      # get_pool_via_in_process_fallback (which read `validated`/`memes`
      # from this return value, not from Redis) had no way to succeed.
      # Success should reflect whether we actually have usable memes, not
      # whether the (optional, best-effort) Redis cache write succeeded.
      { success: validated.any?, size: validated.size, memes: validated, error: validated.empty? ? "No memes passed validation" : nil }
    rescue => e
      log_error("Bootstrap error", e)
      { success: false, size: 0, memes: [], error: e.message }
    end
    
    # Trigger background expansion to full 5K pool
    #
    # IMPORTANT: This is a best-effort, fire-and-forget side effect called
    # right after a successful bootstrap (see get_pool above). It must NEVER
    # raise — if it does, the exception propagates up through get_pool's
    # rescue and discards the memes we just successfully fetched from Reddit,
    # silently degrading every request to the 10-meme local fallback even
    # though bootstrap actually worked. (This happened in production when
    # Sidekiq's Redis `namespace:` option broke perform_async - see
    # config/initializers/sidekiq.rb.)
    def trigger_background_expansion
      if defined?(MemePoolMaintenanceWorker)
        # BUG FIX (Aug 25, 2026, round 11): this used to enqueue the full
        # expansion job immediately (perform_async), stacking a large
        # 1000-meme fetch right on top of the quick bootstrap that had
        # just completed seconds earlier - doubling Reddit API pressure in
        # a short window and increasing the odds of tripping a rate-limit
        # cooldown that then blocks ALL bootstrap attempts (including
        # future safe on-demand ones) for 5 minutes. A short delay lets
        # Reddit "breathe" between the two fetches; the scheduled 5-minute
        # cron (config/sidekiq.yml) would eventually pick this up anyway,
        # so this is purely about spacing out the immediate case.
        if MemePoolMaintenanceWorker.respond_to?(:perform_in)
          MemePoolMaintenanceWorker.perform_in(60)
        else
          MemePoolMaintenanceWorker.perform_async
        end
        AppLogger.info("✅ [PoolManager] Scheduled background expansion to 5,000 memes")
      else
        AppLogger.debug("ℹ️  [PoolManager] Sidekiq unavailable, pool will stay at bootstrap size")
      end
    rescue => e
      log_error("Trigger background expansion error (non-fatal, ignoring)", e)
    end
    
    # Build pool from scratch
    def build_pool!
      AppLogger.info("🔨 [PoolManager] Building pool from scratch...")
      fetch_batch(size: TARGET_POOL_SIZE, priority: :high)
    end
    
    # Fetch a batch of memes with tier-based distribution
    #
    # BUG FIX (Aug 25, 2026, round 11): this used to launch 5 concurrent
    # Concurrent::Future tasks (one per tier), and fetch_from_tier called
    # create_fetcher independently in each - meaning every single
    # fetch_batch call (triggered on a schedule every 5 minutes via
    # MemePoolMaintenanceWorker, AND immediately after every successful
    # on-demand bootstrap via trigger_background_expansion) fired 5
    # simultaneous OAuth token requests plus 5 concurrent waves of
    # subreddit fetches at Reddit. That's a self-inflicted thundering herd
    # far more aggressive than the careful, sequential, single-fetcher
    # on-demand bootstrap path (see bootstrap_pool). When Reddit rate-
    # limited this burst, it tripped BOOTSTRAP_COOLDOWN_KEY for 5 minutes -
    # blocking ALL subsequent bootstrap attempts (including the safe
    # on-demand ones) - and with the pool's 6-hour Redis TTL, once it went
    # empty there was nothing to reliably refill it, explaining the
    # observed "pool works great, then goes to 0 for a while, then
    # sporadically recovers" pattern in production.
    #
    # Fix: create ONE shared fetcher (one OAuth token) and reuse it
    # sequentially across tiers, matching bootstrap_pool's approach.
    def fetch_batch(size:, priority: :normal, replacement_urls: [])
      AppLogger.info("📥 [PoolManager] Fetching batch of #{size} memes (priority: #{priority})")
      
      # Calculate tier distribution
      tier_counts = TIER_DISTRIBUTION.map do |tier, percentage|
        [tier, (size * percentage).to_i]
      end.to_h

      fetcher = create_fetcher

      all_memes = []
      tier_counts.each do |tier, count|
        all_memes.concat(fetch_from_tier(tier, count, fetcher: fetcher))
        break if fetcher.respond_to?(:rate_limited?) && fetcher.rate_limited?
      end
      AppLogger.info("📦 [PoolManager] Fetched #{all_memes.size} memes total")
      
      # Apply quality pipeline, then collapse reposts (same post id or same
      # normalized title at a different CDN URL - Phase 2, item 9).
      validated_memes = dedupe_reposts(quality_filter(all_memes))
      AppLogger.info("✅ [PoolManager] #{validated_memes.size} memes passed quality filter")
      
      # Store in pool
      # Keep usable inventory across small maintenance batches. New snapshots win
      # URL collisions; bounded retention avoids unbounded Redis growth.
      current_pool = get_current_pool
      current_urls = current_pool.map { |m| m['url'] }
      new_urls = validated_memes.map { |m| m['url'] }.uniq - current_urls
      # Retire at most one existing entry per genuinely new usable URL. A
      # duplicate snapshot refresh must not shrink inventory.
      retired_urls = ((replacement_urls & current_urls) - validated_memes.map { |m| m['url'] }).take(new_urls.size)
      retained = current_pool.reject { |m| retired_urls.include?(m['url']) }
      inventory = (validated_memes + retained).uniq { |m| m['url'] }.take(TARGET_POOL_SIZE)
      stored_count = validated_memes.empty? ? 0 : store_in_pool(inventory, expected_pool: current_pool)
      AppLogger.info("💾 [PoolManager] Stored #{stored_count} memes in pool")

      if fetcher.respond_to?(:rate_limited?) && fetcher.rate_limited?
        RedisService.set(BOOTSTRAP_COOLDOWN_KEY, 'true', ttl: BOOTSTRAP_COOLDOWN_TTL)
      elsif stored_count > 0
        # Successful fetch - clear any prior rate-limit cooldown
        RedisService.delete(BOOTSTRAP_COOLDOWN_KEY)
      elsif all_memes.empty?
        # Nothing came back from ANY tier - likely rate-limited across the board.
        # Set cooldown so the next scheduled/on-demand attempt doesn't immediately retry.
        AppLogger.warn("⚠️  [PoolManager] Fetch batch returned 0 memes - applying protective cooldown; cause unconfirmed, inspect provider outcomes")
        RedisService.set(BOOTSTRAP_COOLDOWN_KEY, "true", ttl: BOOTSTRAP_COOLDOWN_TTL)
      end
      
      result = { fetched: all_memes.size, validated: validated_memes.size, stored: stored_count,
        replaced: stored_count > 0 ? retired_urls.size : 0,
        fetched_unique: all_memes.map { |m| m['url'] }.compact.uniq.size,
        validated_unique: validated_memes.map { |m| m['url'] }.compact.uniq.size,
        previous_unique: current_urls.compact.uniq.size,
        candidate_new_unique: new_urls.compact.size,
        planned_unique: inventory.size,
        publication_succeeded: stored_count > 0,
        rate_limited: fetcher.respond_to?(:rate_limited?) && fetcher.rate_limited? }
      AppLogger.info('[PoolManager] Inventory batch outcome', **result)
      result
    rescue => e
      log_error("Fetch batch error", e)
      { fetched: 0, validated: 0, stored: 0, error: e.message }
    end
    
    # Replace stale memes with fresh content
    def replace_stale(percentage: 0.2)
      current_pool = get_current_pool
      stale_count = (current_pool.size * percentage).to_i
      
      AppLogger.info("🔄 [PoolManager] Replacing #{stale_count} stale memes (#{(percentage * 100).to_i}%)")
      
      # Find oldest memes
      stale_urls = find_stale_memes(current_pool, stale_count)
      
      return { replaced: 0 } if stale_count <= 0

      # Keep working inventory until validated, unique replacements exist.
      result = fetch_batch(size: stale_count, replacement_urls: stale_urls)
      { replaced: result.fetch(:replaced, 0) }.tap do |response|
        response[:error] = result[:error] if result[:error]
      end
    rescue => e
      log_error("Replace stale error", e)
      { replaced: 0, error: e.message }
    end

    # Poll for a pool becoming available while another request holds the
    # bootstrap lock. Returns the get_pool-shaped success hash as soon as the
    # pool is populated, or nil if it times out (caller should fall back).
    #
    # Also bails out early (instead of burning the full wait window) if the
    # in-progress bootstrap already confirmed a Reddit rate limit and set the
    # cooldown flag - no point waiting the rest of the timeout for a pool that
    # we already know isn't coming.
    def wait_for_pool(retries, interval)
      retries.times do
        sleep interval

        if RedisService.get(BOOTSTRAP_COOLDOWN_KEY)
          AppLogger.info("⏳ [PoolManager] Concurrent bootstrap hit rate limit - stopping wait early")
          return nil
        end

        pool = get_current_pool
        next if pool.empty?

        AppLogger.info("✅ [PoolManager] Concurrent bootstrap finished - reusing #{pool.size} memes")
        return { success: true, memes: pool, pool_size: pool.size, error: nil }
      end
      nil
    rescue => e
      log_error("Wait for pool error", e)
      nil
    end

    # Get current pool size (public - used by /health and other diagnostics).
    #
    # BUG FIX (Aug 25, 2026, round 10): this was accidentally defined below
    # the `private` marker further down in this file, even though it's a
    # legitimate public API used by routes/health.rb's meme_pool check
    # (which previously had no way to see MemePoolManager's real pool size
    # at all, and instead reported on a wholly separate, largely-unused
    # legacy cache - see the matching fix in routes/health.rb).
    def get_pool_size
      cached_count = RedisService.get('meme_pool:count')
      return cached_count.to_i if cached_count
      
      pool = get_current_pool
      pool.size
    rescue => e
      log_error("Get pool size error", e)
      0
    end
    
    private
    
    # Fetch memes from a specific tier.
    #
    # Accepts an optional pre-built `fetcher:` so callers doing multiple
    # tier fetches in one batch (see fetch_batch) can share a single OAuth
    # token instead of each tier independently authenticating with Reddit.
    def fetch_from_tier(tier, count, fetcher: nil)
      return [] if count <= 0
      AppLogger.info("  📍 [PoolManager] Fetching #{count} memes from #{tier}")
      
      subreddits = load_tier_subreddits(tier)
      return [] if subreddits.empty?
      # Budget against actual requested communities, not the entire tier before
      # RedditFetcherService's OAuth cap silently samples it. Rotate each batch.
      subreddits = subreddits.uniq.sample([subreddits.uniq.size, 25].min)
      
      # Calculate memes per subreddit
      memes_per_sub = [[(count.to_f / subreddits.size).ceil, 1].max, 100].min
      
      # Use Reddit Fetcher Service
      fetcher ||= create_fetcher
      memes = fetcher.fetch_memes(subreddits, limit: memes_per_sub, pages: 2)
      
      AppLogger.info("  ✅ [PoolManager] Got #{memes.size} memes from #{tier}")
      memes
    rescue => e
      log_error("Fetch from tier #{tier} error", e)
      []
    end
    
    # Cheap shared cold-start/maintenance policy, without network probes or the
    # optional pipeline. Renderability is not availability, moderation or humor.
    def basic_candidate_valid?(meme)
      meme.is_a?(Hash) && !!MediaUrl.safe(meme['url']) &&
        %w[title subreddit].all? { |key| meme[key].is_a?(String) && !meme[key].strip.empty? }
    end

    # Apply quality pipeline to filter memes
    def quality_filter(memes)
      return [] if memes.empty?
      candidates = memes.select { |meme| basic_candidate_valid?(meme) }
      pipeline_enabled = !!defined?(QualityPipelineService)
      
      accepted = if pipeline_enabled
        candidates.select { |meme| QualityPipelineService.passes_all_gates?(meme) }
      else
        # Structural/rendering validation only, not moderation or humor scoring.
        candidates
      end
      AppLogger.info('[PoolManager] Candidate filter outcome',
        input_count: memes.size, basic_rejected: memes.size - candidates.size,
        optional_rejected: candidates.size - accepted.size, accepted_count: accepted.size,
        pipeline_enabled: pipeline_enabled, evaluation_failed: false)
      accepted
    rescue => e
      # Evaluation exceptions may contain candidate URLs/content. Log aggregate
      # failure only; accepted_count is zero even if earlier candidates passed.
      AppLogger.warn('[PoolManager] Candidate filter outcome',
        input_count: memes.size, basic_rejected: candidates ? memes.size - candidates.size : nil,
        optional_rejected: nil, accepted_count: 0,
        pipeline_enabled: !!defined?(QualityPipelineService), evaluation_failed: true)
      # An evaluation failure is not approval. Reject this new batch; callers
      # retain the working pool when no candidates pass. Do not claim moderation
      # or humor/readability guarantees from the basic metadata fallback above.
      []
    end
    
# Categorize memes by their subreddit tier - FIXED July 13: NOW CREATES ALL 5 POOLS
def categorize_by_tier(memes)
  return { fresh: [], trending: [], surprise: [], diverse: [], random: [] } if memes.empty?
  
  categorized = { fresh: [], trending: [], surprise: [], diverse: [], random: [] }
  tier_map = load_subreddit_tier_map

  # Dec 12, 2026 (Meme Quality Roadmap Phase 1, item 8): the old rule
  # `likes >= 50 || upvote_ratio >= 0.8` classified nearly every top?t=week
  # post from a large sub as trending, so the trending pool ~= the entire
  # pool. Trending now means top-decile engagement within this batch.
  batch_likes = memes.filter_map { |m| m['likes'] if m['likes'].is_a?(Numeric) && m['likes'] > 0 }
  trending_floor = if batch_likes.size >= 10
                     batch_likes.sort[(batch_likes.size * 0.9).floor]
                   else
                     # Small batches: fall back to a real engagement bar so
                     # "trending" still means something.
                     500
                   end

  memes.each do |meme|
    subreddit = meme["subreddit"]&.downcase
    next unless subreddit

    tier = tier_map[subreddit] || 5
    likes = meme['likes'].to_i

    # Fresh: Tier 1 (Peak humor, relationships)
    if tier == 1
      categorized[:fresh] << meme
    end

    # Trending: top-decile engagement within this fetch batch
    if likes >= trending_floor
      categorized[:trending] << meme
    end
    
    # Surprise: Tier 2-3 (Viral + Niche)
    if [2, 3].include?(tier)
      categorized[:surprise] << meme
    end
    
    # Diverse: Tier 4-5 (Visual + Wholesome)
    if [4, 5].include?(tier)
      categorized[:diverse] << meme
    end
    
    # Random: Everything
    categorized[:random] << meme
  end
  
  AppLogger.info("📊 [PoolManager] Categorized: fresh=#{categorized[:fresh].size}, trending=#{categorized[:trending].size}, surprise=#{categorized[:surprise].size}, diverse=#{categorized[:diverse].size}, random=#{categorized[:random].size}")
  categorized
end

# Load subreddit → tier mapping from YAML
def load_subreddit_tier_map
  return @tier_map if @tier_map
  
  yaml_path = File.join(__dir__, '../../data/subreddits.yml')
  data = YAML.load_file(yaml_path)
  
  @tier_map = {}
  data['tier_1']&.each { |sub| @tier_map[sub.downcase] = 1 }
  data['tier_2']&.each { |sub| @tier_map[sub.downcase] = 2 }
  data['tier_3']&.each { |sub| @tier_map[sub.downcase] = 3 }
  data['tier_4']&.each { |sub| @tier_map[sub.downcase] = 4 }
  data['tier_5']&.each { |sub| @tier_map[sub.downcase] = 5 }
  
  AppLogger.info("📚 [PoolManager] Loaded tier map: #{@tier_map.size} subreddits")
  @tier_map
rescue => e
  AppLogger.error("⚠️  [PoolManager] Failed to load tier map: #{e.message}")
  {}
end

# Get memes from a specific tier pool (July 13, 2026 - Redis Lists)
def get_tier_pool(pool_name)
  list_key = "meme_pool:#{pool_name}_ids"
  meme_ids = RedisService.lrange(list_key, 0, -1)
  return [] if meme_ids.empty?
  
  # Fetch full meme data for each ID
  memes = meme_ids.map do |meme_id|
    json = RedisService.hget("meme:data", meme_id)
    JSON.parse(json) if json
  end.compact
  
  memes
rescue => e
  AppLogger.error("⚠️  Failed to get tier pool '#{pool_name}': #{e.message}")
  []
end

    # Store memes using DUAL FORMAT (July 13, 2026 - Comprehensive Fix)
    # Stores both JSON blobs (backward compat) and Redis Lists (new arch)
    def store_in_pool(memes, expected_pool: nil)
      return 0 if memes.empty?
      # Capture before payload preparation adds IDs to shared meme objects.
      expected_snapshot = expected_pool.to_json unless expected_pool.nil?
      
      # Categorize memes by tier (now returns 5 pools!)
      categorized = categorize_by_tier(memes)
      
      # Deduplicate and limit each pool
      categorized.each do |pool, pool_memes|
        categorized[pool] = pool_memes.uniq { |m| m['url'] }.take(TARGET_POOL_SIZE)
      end
      
      # Prepare all payloads before opening the transaction. Stable fallback IDs
      # avoid duplicating media hash fields across Ruby processes/restarts.
      all_memes = categorized.values.flatten.uniq { |m| m['url'] }
      all_memes.each do |meme|
        meme['id'] ||= Digest::SHA256.hexdigest(meme.fetch('url'))
      end
      media = all_memes.map { |meme| [meme['id'], meme.to_json] }.to_h
      payloads = categorized.map do |pool_name, pool_memes|
        ["meme_pool:#{pool_name}", pool_memes.to_json,
         "meme_pool:#{pool_name}_ids", pool_memes.map { |meme| meme.fetch('id') }]
      end
      unique_count = categorized.fetch(:random).size
      complete_pool = all_memes.to_json
      refreshed_at = Time.now.to_i

      # One connection/EXEC prevents readers seeing lists cleared and only partly
      # rebuilt. Redis transactions do not roll back runtime command errors.
      published = RedisService.with_redis do |redis|
        redis.watch('meme_pool') do
          unless expected_snapshot.nil?
            observed = redis.get('meme_pool')
            observed_pool = observed.nil? ? [] : JSON.parse(observed)
            if observed_pool != JSON.parse(expected_snapshot)
              AppLogger.info('[PoolManager] Publication skipped: pool snapshot changed')
              next nil
            end
          end
          redis.multi do |transaction|
            media.each { |id, json| transaction.hset('meme:data', id, json) }
            payloads.each do |json_key, json, list_key, ids|
              transaction.setex(json_key, 21600, json)
              transaction.del(list_key)
              unless ids.empty?
                transaction.rpush(list_key, ids)
                transaction.expire(list_key, 21600)
              end
            end
            transaction.setex('meme_pool', 21600, complete_pool)
            transaction.setex('meme_pool:count', 21600, unique_count)
            transaction.setex('meme_pool:initialized', 21600, 'true')
            transaction.setex('meme_pool:last_refresh', 21600, refreshed_at)
          end
        end
      ensure
        # redis-rb does not necessarily UNWATCH when a watch block returns
        # without EXEC. Never return a watched connection to the shared pool.
        redis.unwatch
      end
      return 0 unless published.is_a?(Array) && !published.empty? &&
                      published.none? { |reply| reply.is_a?(Exception) }

      unique_count
    rescue => e
      log_error("Store in pool error", e)
      0
    end
    
    # Get current pool from Redis
    #
    # BUG FIX (Aug 25, 2026, round 12): this used to call JSON.parse(cached)
    # on the result of RedisService.get('meme_pool') - but RedisService#get
    # already parses JSON internally via its private parse_value helper
    # before returning (see redis_service.rb), so `cached` here is already
    # a plain Ruby Array, not a JSON string. Calling JSON.parse on an Array
    # raises "no implicit conversion of Array into String" - and since this
    # is the ONLY way get_pool ever reads a populated pool back out of
    # Redis, this meant that as soon as store_in_pool successfully wrote a
    # real pool (confirmed by the "✅ Stored N memes" log lines), every
    # subsequent get_current_pool call blew up, size fell back to 0, and
    # get_pool treated the pool as perpetually empty - triggering another
    # bootstrap attempt on every single request, which then hit "another
    # request is bootstrapping" or the on-demand cooldown, and fell all
    # the way back to the 10-meme local pool. The real pool was being
    # written successfully the whole time; it could just never be read
    # back.
    def get_current_pool
      cached = RedisService.get('meme_pool')
      return cached if cached.is_a?(Array)
      return JSON.parse(cached) if cached.is_a?(String)
      
      []
    rescue => e
      log_error("Get current pool error", e)
      []
    end
    
    # Find stale memes (oldest by timestamp)
    def find_stale_memes(pool, count)
      return [] if pool.empty?
      
      # Re-fetching a weekly-top post must not rejuvenate its source age.
      now = Time.now
      sorted = pool.sort_by do |meme|
        timestamps = %w[created_at fetched_at].filter_map do |field|
          value = meme[field]
          next unless value.is_a?(String)
          parsed = Time.parse(value) rescue nil
          parsed if parsed && parsed.to_f > 0 && parsed <= now
        end
        timestamps.first || now
      end
      
      # Take oldest N memes
      sorted.first(count).map { |m| m["url"] }
    rescue => e
      log_error("Find stale memes error", e)
      []
    end
    
    # Availability probe (Meme Quality Roadmap Phase 2, item 10): validation
    # at ingestion is URL-shape only, so broken images used to be discovered
    # by users. Sample the pool during maintenance, HEAD-probe in bounded
    # threads, and retire only definitive failures (403/404/410); timeouts
    # and 5xx are "unknown" and the entry is kept.
    AVAILABILITY_PROBE_SAMPLE = 20
    AVAILABILITY_PROBE_THREADS = 8
    AVAILABILITY_PROBE_TIMEOUT = 4
    AVAILABILITY_DEAD_CODES = [403, 404, 410].freeze

    def probe_pool_availability!(sample_size: AVAILABILITY_PROBE_SAMPLE)
      remote = get_current_pool.select do |m|
        m.is_a?(Hash) && m['url'].is_a?(String) && m['url'].start_with?('http')
      end
      return { probed: 0, retired: 0, unknown: 0 } if remote.empty?

      sample = remote.sample([sample_size, remote.size].min)
      queue = Queue.new
      sample.each { |m| queue << m }
      results = Concurrent::Array.new
      [AVAILABILITY_PROBE_THREADS, sample.size].min.times.map do
        Thread.new do
          loop do
            meme = begin
              queue.pop(true)
            rescue ThreadError
              nil
            end
            break unless meme

            results << [meme['url'], probe_url_status(meme['url'])]
          end
        end
      end.each(&:join)

      dead = results.select { |_, status| status == :dead }.map(&:first)
      retired = dead.empty? ? 0 : remove_from_pool(dead)
      outcome = { probed: sample.size, retired: retired,
                  unknown: results.count { |_, status| status == :unknown } }
      AppLogger.info('[PoolManager] Availability probe outcome', **outcome)
      outcome
    rescue => e
      log_error('Availability probe error', e)
      { probed: 0, retired: 0, unknown: 0, error: true }
    end

    def probe_url_status(url)
      uri = URI.parse(url)
      return :unknown unless uri.is_a?(URI::HTTP)

      request_uri = uri.request_uri
      code = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                             read_timeout: AVAILABILITY_PROBE_TIMEOUT,
                             open_timeout: AVAILABILITY_PROBE_TIMEOUT) do |http|
        http.request(Net::HTTP::Head.new(request_uri.empty? ? '/' : request_uri)).code.to_i
      end
      return :alive if (200..399).cover?(code)
      return :dead if AVAILABILITY_DEAD_CODES.include?(code)

      :unknown
    rescue StandardError
      :unknown
    end

    # Repost detection (Meme Quality Roadmap Phase 2, item 9): pool dedup was
    # exact-URL only, so the same meme re-uploaded to a different CDN URL
    # re-entered the pool. Full perceptual hashing needs an image-download +
    # decode pipeline (no image gems in the Gemfile); this dependency-free
    # variant collapses the common repost shapes: same Reddit post id and
    # same normalized title (length-gated so generic titles like "me irl"
    # don't false-positive). Keeps the highest-engagement copy.
    MIN_REPOST_TITLE_LENGTH = 12

    def dedupe_reposts(memes)
      return [] if memes.empty?

      # uniq by post id only among memes that carry one - otherwise every
      # id-less meme would collapse to a single entry (they all share nil).
      by_url = memes.uniq { |m| m['url'] }
      with_id, without_id = by_url.partition { |m| m['reddit_post_id'] }
      candidates = without_id + with_id.uniq { |m| m['reddit_post_id'] }
      titled, untitled = candidates.partition { |m| normalize_repost_title(m['title']) }
      kept_titles = titled
                    .group_by { |m| normalize_repost_title(m['title']) }
                    .map { |_, group| group.max_by { |m| m['likes'].to_i } }
      kept = untitled + kept_titles
      removed = candidates.size - kept.size
      if removed > 0
        AppLogger.info('[PoolManager] Repost dedup outcome', input: memes.size, kept: kept.size, reposts_removed: removed)
      end
      kept
    end

    def normalize_repost_title(title)
      normalized = title.to_s.downcase.gsub(/[^a-z0-9 ]/i, ' ').gsub(/\s+/, ' ').strip
      normalized.length >= MIN_REPOST_TITLE_LENGTH ? normalized : nil
    end

    # Remove memes from pool by URL
    def remove_from_pool(urls)
      return 0 if urls.empty?
      
      pool = get_current_pool
      original_size = pool.size
      
      # Filter out URLs to remove
      updated_pool = pool.reject { |m| urls.include?(m["url"]) }
      
      # Update Redis
      RedisService.set('meme_pool', updated_pool.to_json)
      RedisService.set('meme_pool:count', updated_pool.size)
      
      original_size - updated_pool.size
    rescue => e
      log_error("Remove from pool error", e)
      0
    end
    
    # Load subreddits for a specific tier
    def load_tier_subreddits(tier)
      data = YAML.load_file('data/subreddits.yml', aliases: true)
      data[tier.to_s] || []
    rescue => e
      log_error("Load tier subreddits error for #{tier}", e)
      []
    end
    
    # Create Reddit fetcher with appropriate auth
    # Using standard RedditFetcherService (TurbochargedRedditFetcher deleted during cleanup)
    def create_fetcher(use_turbo: false)
      client_id = ENV['REDDIT_CLIENT_ID'].to_s.strip
      client_secret = ENV['REDDIT_CLIENT_SECRET'].to_s.strip
      
      fetcher_class = RedditFetcherService  # Always use standard fetcher

      # BUG FIX (Aug 25, 2026): render.yaml previously set these via
      # `value: ${REDDIT_CLIENT_ID}`, which a Render Blueprint does NOT
      # shell-interpolate - it stores the literal placeholder string. That
      # made ENV['REDDIT_CLIENT_ID'] non-empty but garbage, so this method
      # believed OAuth was configured, attempted (and always failed) a
      # token request, and silently fell back to the aggressively
      # rate-limited unauthenticated endpoint - the app then only ever
      # served the 10-meme local fallback pool with API memes never
      # rendering. Detect this specific misconfiguration shape explicitly
      # so it surfaces as a clear, actionable log line instead of a vague
      # downstream "0 memes" symptom. (Fixed properly at the source in
      # render.yaml via `sync: false`, but this guard protects against the
      # same class of copy/paste mistake in any environment.)
      if client_id.match?(/\A\$\{.*\}\z/) || client_secret.match?(/\A\$\{.*\}\z/)
        AppLogger.error(
          "⚠️  [PoolManager] REDDIT_CLIENT_ID/SECRET look like unresolved " \
          "placeholder strings (e.g. \"\#{REDDIT_CLIENT_ID}\") rather than real " \
          "credentials - check your deployment platform's env var config " \
          "(Render Blueprints require `sync: false` for secrets, not " \
          "`value: \#{VAR}` shell interpolation, which isn't supported)."
        )
        client_id = ''
        client_secret = ''
      end
      
      if !client_id.empty? && !client_secret.empty?
        require 'oauth2'
        
        client = OAuth2::Client.new(
          client_id,
          client_secret,
          site: "https://www.reddit.com",
          authorize_url: "/api/v1/authorize",
          token_url: "/api/v1/access_token"
        )
        
        token = client.client_credentials.get_token(scope: "read")
        fetcher_class.new(auth_strategy: :oauth, access_token: token.token)
      else
        fetcher_class.new(auth_strategy: :static)
      end
    rescue => e
      log_error("Create fetcher error", e)
      fetcher_class.new(auth_strategy: :static)
    end
    
    # Centralized error logging
    def log_error(context, error)
      message = error.is_a?(String) ? error : error.message
      AppLogger.warn("⚠️  [PoolManager] #{context}: #{message}")
      
      if defined?(Sentry) && error.is_a?(Exception)
        Sentry.capture_exception(error, extra: { context: context })
      end
    end
  end
end
