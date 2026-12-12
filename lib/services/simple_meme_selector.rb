# frozen_string_literal: true

# SimpleMemeSelector - The 80/20 Solution
# 
# PURPOSE: Replace 2,500+ lines of complex selection logic with 50 clean lines
# 
# BEFORE:
# - DiversityEngineService (291 lines)
# - MemeSelectionService (456 lines)  
# - Pool rotation, weighted scoring, contextual boosts, etc.
# 
# AFTER:
# - This file (50 lines)
# - Simple, fast, effective
# 
# ALGORITHM:
# 1. Get unseen memes (via ViewingHistoryService)
# 2. Optionally boost fresh content (10% of time)
# 3. Random selection
# 4. Mark as seen
# 
# Expected Results:
# - Same or BETTER user engagement
# - Easier to debug
# - Faster performance
# - More maintainable
#
# Date: July 21, 2026
# Author: Senior Developer Audit

require 'set'

module MemeExplorer
  class SimpleMemeSelector
    # Owner-directed editorial pilot, not inferred humor/politics classification.
    # Selection-only: no provider budget changes, deletions or unseen bypass.
    # Dec 12, 2026 taste rebalance ("still boring"): dropped adviceanimals
    # (generic big-sub content, also demoted to tier_2 in subreddits.yml);
    # added distinctive format/absurdist comedy sources.
    HUMOR_FIRST_SOURCES = %w[memes dankmemes me_irl meirl 2meirl4meirl
      wholesomememes starterpacks antimeme bonehurtingjuice programmerhumor
      prequelmemes lotrmemes animalsbeingderps reactiongifs highqualitygifs
      comedyheaven holup blursedimages bikinibottomtwitter historymemes
      trippinthroughtime fakehistoryporn marvelmemes animalsbeingjerks
      contagiouslaughter unexpected yesyesyesyesno nonononoyes bettereveryloop
      youseeingthisshit speedoflobsters sbubby shitposting okbuddyretard
      gamingmemes minecraftmemes crappydesign expectationvsreality
      photoshopbattles hmmm atbge redneckengineering whatcouldgowrong
      instant_regret therewasanattempt eyebleach aww rarepuppers
      comedynecrophilia comedynecromancy comedyhomicide suspiciouslyspecific
      blursed boottoobig].freeze
    COMMENTARY_SOURCES = %w[whitepeopletwitter blackpeopletwitter murderedbywords
      clevercomebacks suicidebywords kamikazebywords genz antiwork
      aboringdystopia publicfreakout actualpublicfreakouts scottishpeopletwitter
      tinder bumble dating dating_advice dating_fails niceguys nicegirls
      creepypms choosingbeggars sadcringe cringetopia justneckbeardthings
      amitheasshole tifu confession offmychest trueoffmychest outoftheloop
      explainlikeimfive nostupidquestions tooafraidtoask lifehacks lifeprotips
      youshouldknow todayilearned recruitinghell linkedinlunatics brandnewsentence
      rareinsults nottheonion].freeze

    class << self
      def humor_first_enabled?
        ENV['ENABLE_HUMOR_FIRST_MIX'] != 'false'
      end

      # Main selection method
      # @param all_memes [Array] Pool of all available memes
      # @param session_id [String] User session identifier
      # @param options [Hash] Optional configuration
      # @param user_id [Integer, nil] Logged-in user id, for personalization
      # @return [Hash] Selected meme
      #
      # ROADMAP.md Phase 1 ("Feed real per-user signal ... back into
      # MemePoolManager's tier-distributed pool selection weighting"):
      # this is the actual, live selection algorithm - the one
      # routes/random_meme.rb's real /random.json calls on every request
      # after the first page load (confirmed via grep: it's the only
      # caller in the whole app). Before this change, it had ZERO
      # per-user personalization: `weighted_sample` below only weighted
      # by global likes/views, the exact same for every user regardless
      # of what they've liked/saved before. The separate
      # `apply_user_preferences`/`get_time_based_pools`/
      # `user_subreddit_preferences` machinery
      # (lib/helpers/meme_pool_helpers.rb) that reads per-user subreddit
      # preference scores was never actually in this code path at all -
      # it's built on top of `navigate_meme_unified`
      # (lib/helpers/meme_navigation_helpers.rb), which nothing in the
      # live app calls (confirmed via grep, same way `update_user_preference`
      # was found to be uncalled). So even with `user_subreddit_preferences`
      # now actually being populated (see EngagementService.track_like/
      # track_save), that data structurally could not have influenced a
      # single real meme selection. Threading `user_id` through here -
      # not switching to the unused pool-selection path - is what
      # actually closes the loop, since this is the code real traffic runs.
      def select(all_memes, session_id, options = {})
        user_id = options[:user_id] || options['user_id']
        last_subreddit = (options[:last_subreddit] || options['last_subreddit']).to_s.strip.downcase
        recent_subreddits = Array(options[:recent_subreddits] || options['recent_subreddits']).map { |s| s.to_s.strip.downcase }.reject(&:empty?)
        return all_memes.sample if all_memes.empty?
        
        # 1. Filter out previously seen memes, known broken media (failure_count >= 2),
        # and deduplicate crossposted identical titles
        all_memes = deduplicate_crossposts(
          all_memes.uniq { |m| m['url'] || m[:url] || m['file'] || m[:file] || m['id'] || m[:id] }
        )
        if all_memes.size > 1
          broken = broken_urls_set
          if broken.any?
            healthy = all_memes.reject do |m|
              url = (m['url'] || m[:url] || m['file'] || m[:file]).to_s
              broken.include?(url)
            end
            all_memes = healthy unless healthy.empty?
          end
        end
        seen = ViewingHistoryService.get_seen_memes(session_id)
        if user_id && !session_id.to_s.start_with?('user:')
          account_seen = ViewingHistoryService.get_seen_memes("user:#{user_id}")
          seen = (seen + account_seen).uniq unless account_seen.empty?
        end
        seen_lookup = seen.to_set
        unseen = all_memes.reject do |meme|
          meme_id = meme['url'] || meme[:url] || meme['file'] || meme[:file] || meme['id'] || meme[:id]
          seen_lookup.include?(meme_id.to_s)
        end
        
        # 2. Preserve history on exhaustion. Replay the least recently selected
        # item instead of making the entire pool (including the last item) unseen.
        exhausted = unseen.empty?
        if unseen.empty?
          recency = seen.each_with_index.to_h
          oldest = all_memes.min_by do |m|
            id = m['url'] || m[:url] || m['file'] || m[:file] || m['id'] || m[:id]
            recency.fetch(id.to_s, -1)
          end
          unseen = [oldest]
        end
        
        # 3. Optionally boost fresh content (on first impression of session, or 10% of the time)
        pool = unseen
        if options[:boost_fresh] != false && (last_subreddit.empty? || rand < 0.1)
          fresh = unseen.select { |m| fresh?(m) }
          if (last_subreddit.empty? && fresh.any?) || fresh.size > 10
            pool = fresh
            AppLogger.debug("[SimpleMemeSelector] Using fresh pool: #{fresh.size} memes")
          end
        end
        
        # 4. Selection: weight towards higher-engagement memes (likes/views)
        # when we have that data, otherwise fall back to pure uniform random.
        # Unseen-first applies while eligible URLs remain. Redis availability,
        # history expiry/eviction and visual reposts limit repeat protection;
        # engagement weighting is not evidence of humor quality.
        #
        # ROADMAP.md Phase 1: when logged in, also fold in this specific
        # user's subreddit preferences (real signal from likes/saves - see
        # EngagementService#bump_subreddit_preference) as a per-user
        # multiplier on top of the global engagement weight, rather than
        # letting every user see the identical weighting. `user_prefs`
        # is a plain lookup, not a route-context call, so it works from
        # this plain Ruby class - unlike the separate, previously-unused
        # apply_user_preferences path this replaces functionally.
        user_prefs = user_id ? subreddit_preferences_for(user_id) : {}
        session_prefs = options[:session_prefs] || options['session_prefs']
        if session_prefs.is_a?(Hash) && session_prefs.any?
          session_prefs.each do |sub, weight|
            key = sub.to_s.strip.downcase
            next if key.empty?
            bounded = [[weight.to_f, 1.0].max, 2.5].min
            user_prefs[key] = [user_prefs[key].to_f, bounded].max if bounded > 1.0
          end
        end
        # Meme Quality Roadmap Phase 3, item 15: "Less of this" writes a
        # negative preference (session[:diminished_subreddits] via
        # POST /api/less-of-this). The session_prefs channel above only
        # carries boosts (>1.0), so diminish arrives as its own option.
        diminished = options[:diminished_subreddits] || options['diminished_subreddits']
        Array(diminished).each do |sub|
          key = sub.to_s.strip.downcase
          user_prefs[key] = 0.15 unless key.empty?
        end
        selected = weighted_sample(pool, user_prefs, last_subreddit: last_subreddit, recent_subreddits: recent_subreddits)
        selection_method = if selected && !user_prefs.empty?
                             'personalized_weighted_random'
                           elsif selected && has_engagement_data?(pool)
                             'weighted_random'
                           else
                             'simple_random'
                           end
        selected ||= pool.sample

        # 5. Mark as seen (for next time) - skipped when the caller passes
        # defer_mark: true (feed.view_on_render prefetch path: the meme has
        # only been selected, not viewed; the client reports the render via
        # POST /api/viewed instead - see routes/random_meme.rb).
        selected = selected.dup
        meme_id = selected['url'] || selected[:url] || selected['file'] || selected[:file] || selected['id'] || selected[:id]
        defer_mark = options[:defer_mark] || options['defer_mark']
        ViewingHistoryService.mark_seen(session_id, meme_id.to_s) unless defer_mark
        
        # 6. Add metadata for debugging
        selected['selection_method'] = selection_method
        selected['pool_size'] = pool.size
        selected['total_unseen'] = unseen.size
        selected['total_unseen'] = 0 if exhausted
        selected['inventory_exhausted'] = exhausted
        
        AppLogger.debug("[SimpleMemeSelector] Selected meme from pool of #{pool.size} (#{unseen.size} unseen total)")
        
        selected
      end
      
      # Alias for compatibility with existing code
      def select_random_meme(memes, session_id:, preferences: {}, **_opts)
        select(memes, session_id, preferences)
      end

      # Called by report_broken_image (lib/helpers/meme_navigation_helpers.rb)
      # on every broken-image report, so the 60s broken_urls_set memo below
      # never delays exclusion of a meme that just crossed the
      # failure_count >= 2 threshold. Public for that caller; not part of
      # the selection API.
      def bust_broken_urls_cache!
        broken_urls_cache_mutex.synchronize do
          @broken_urls_cache = nil
          @broken_urls_cache_at = nil
        end
      end

      private

      # Does this pool actually carry likes/views data worth weighting on?
      # Local placeholder memes and freshly-fetched Reddit posts often have
      # no stats yet, in which case weighting would be a no-op anyway.
      def has_engagement_data?(pool)
        pool.any? { |m| (m['likes'] || m[:likes]).to_i > 0 || (m['views'] || m[:views]).to_i > 0 }
      end

      # ROADMAP.md Phase 1: real per-user signal, read fresh on every
      # selection call rather than cached - preference_score changes on
      # every like/save (EngagementService#bump_subreddit_preference),
      # and this is a single indexed lookup by user_id, not the kind of
      # expensive query that needs its own caching layer on top of
      # SelectionBenchmark's own :selection stage timing. Fails safe to
      # {} (i.e. no personalization applied, identical to the previous
      # behavior) on any DB error - this must never be able to break
      # the core selection loop.
      def subreddit_preferences_for(user_id)
        return {} unless user_id && defined?(DB) && DB

        rows = DB.execute(
          "SELECT subreddit, preference_score FROM user_subreddit_preferences WHERE user_id = ?",
          [user_id]
        )
        rows.each_with_object({}) do |row, hash|
          subreddit = (row['subreddit'] || row[:subreddit]).to_s.downcase
          hash[subreddit] = (row['preference_score'] || row[:preference_score]).to_f
        end
      rescue => e
        AppLogger.warn("[SimpleMemeSelector] subreddit_preferences_for failed: #{e.message}") if defined?(AppLogger)
        {}
      end

      # SelectionBenchmark (production /metrics, Dec 5, 2026) showed the
      # :selection stage dominating end-to-end /random latency (p95 142ms
      # of 154ms total). The biggest avoidable per-request cost inside it
      # was this query: a full broken_images scan on EVERY selection, even
      # though the table changes only when report_broken_image runs (rare -
      # prod broken_images_count was 0 at the time). Memoized in-process
      # with a 60s TTL - safe under this app's documented single-Puma-worker
      # design (config/puma.rb, ARCHITECTURE.md), and 60s of staleness here
      # only means a newly-reported-broken meme might be served for up to a
      # minute longer. Busted eagerly by .bust_broken_urls_cache! when a
      # report crosses the failure_count >= 2 threshold. Fails safe to an
      # empty Set (no filtering) on any DB error - must never break the
      # core selection loop.
      BROKEN_URLS_CACHE_TTL = 60

      # Called by report_broken_image via the public wrapper above.
      def broken_urls_cache_mutex
        @broken_urls_cache_mutex ||= Mutex.new
      end

      def broken_urls_set
        return Set.new unless defined?(DB) && DB

        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        broken_urls_cache_mutex.synchronize do
          if @broken_urls_cache && (now - @broken_urls_cache_at) < BROKEN_URLS_CACHE_TTL
            return @broken_urls_cache
          end

          rows = DB.execute("SELECT url FROM broken_images WHERE failure_count >= 2")
          @broken_urls_cache = rows.each_with_object(Set.new) do |row, set|
            url = (row['url'] || row[:url]).to_s
            set.add(url) unless url.empty?
          end
          @broken_urls_cache_at = now
          @broken_urls_cache
        end
      rescue => e
        AppLogger.warn("[SimpleMemeSelector] broken_urls_set failed: #{e.message}") if defined?(AppLogger)
        Set.new
      end

      # Weighted random selection by engagement score (likes/views),
      # optionally scaled by this specific user's subreddit preference.
      # score = sqrt(likes * 2 + views), with a floor so untested memes
      # still have a fair (if smaller) chance of being shown — this keeps
      # discovery alive instead of only ever surfacing already-popular memes.
      #
      # ROADMAP.md Phase 1: `user_prefs` maps a downcased subreddit name
      # to its preference_score (default 1.0 for an unknown/neutral
      # subreddit, so a user with no signal for a given subreddit sees
      # the exact same weighting as before this change - this only ever
      # boosts, never penalizes, since preference_score only increases).
      def weighted_sample(pool, user_prefs = {}, last_subreddit: nil, recent_subreddits: nil)
        return nil if pool.empty?
        last_sub = last_subreddit.to_s.strip.downcase
        recent_subs = Array(recent_subreddits).map { |s| s.to_s.strip.downcase }.reject { |s| s.empty? || s == last_sub }.uniq
        has_alternative_sub = !last_sub.empty? && pool.any? { |item| (item['subreddit'] || item[:subreddit]).to_s.downcase != last_sub }
        all_recent = (recent_subs + [last_sub]).reject(&:empty?).to_set
        has_non_recent_sub = recent_subs.any? && pool.any? { |item| !all_recent.include?((item['subreddit'] || item[:subreddit]).to_s.downcase) }

        weights = pool.map do |m|
          likes = (m['likes'] || m[:likes]).to_i
          views = (m['views'] || m[:views]).to_i
          score = Math.sqrt((likes * 2 + views).to_f)
          score = [score, 0.1].max
          source = (m['subreddit'] || m[:subreddit]).to_s.downcase

          if user_prefs.any?
            score *= (user_prefs[source] || 1.0)
          end

          if humor_first_enabled?
            score *= 2.0 if HUMOR_FIRST_SOURCES.include?(source)
            score *= 0.15 if COMMENTARY_SOURCES.include?(source)
            title_len = (m['title'] || m[:title]).to_s.strip.length
            score *= 1.25 if title_len.between?(1, 80)
            score *= 0.35 if title_len > 160
            if likes > 0 && views > 0
              conversion_boost = [likes.to_f / [views, 5].max, 1.5].min
              score *= (1.0 + conversion_boost)
            elsif views >= 25 && likes == 0
              score *= 0.4
            end
            w = (m['width'] || m[:width]).to_i
            h = (m['height'] || m[:height]).to_i
            if w > 0 && h > 0 && (h.to_f / w) > 2.4 && !HUMOR_FIRST_SOURCES.include?(source)
              score *= 0.3
            end
          end

          # Dec 12, 2026 taste rebalance ("still boring"): exploration bonus.
          # Communities outside the recent window get a mild lift so the feed
          # keeps surfacing new flavors instead of cycling the same few subs.
          # Uniform at session start (recent window empty) - a harmless no-op.
          score *= 1.3 if !recent_subs.include?(source) && source != last_sub

          if has_alternative_sub && source == last_sub
            score *= 0.25
          elsif has_non_recent_sub && recent_subs.include?(source)
            score *= 0.5
          end

          score
        end

        total_weight = weights.sum
        return pool.sample if total_weight <= 0

        r = rand * total_weight
        cumulative = 0
        pool.each_with_index do |meme, idx|
          cumulative += weights[idx]
          return meme if cumulative >= r
        end

        pool.last
      end
      
      # Check if meme is fresh (created in last 24 hours)
      def fresh?(meme)
        return false unless meme['created_at'] || meme[:created_at]
        
        created_str = (meme['created_at'] || meme[:created_at]).to_s
        created = Time.parse(created_str) rescue nil
        
        return false unless created
        
        created > 24.hours.ago
      end

      GENERIC_TITLES = %w[me_irl meirl hmmm holup meme memes dankmemes IRL].freeze

      # Collapse crossposts that share an identical substantive normalized title
      # (>12 chars, non-generic) to the highest-engagement instance.
      def deduplicate_crossposts(memes)
        return memes if memes.size <= 1
        seen_titles = {}
        result = []

        memes.each do |meme|
          raw_title = (meme['title'] || meme[:title]).to_s
          sig = normalize_title_signature(raw_title)
          if sig.nil?
            result << meme
            next
          end

          existing_idx = seen_titles[sig]
          if existing_idx.nil?
            seen_titles[sig] = result.size
            result << meme
          else
            existing = result[existing_idx]
            existing_eng = (existing['likes'] || existing[:likes]).to_i * 2 + (existing['views'] || existing[:views]).to_i
            candidate_eng = (meme['likes'] || meme[:likes]).to_i * 2 + (meme['views'] || meme[:views]).to_i
            result[existing_idx] = meme if candidate_eng > existing_eng
          end
        end

        result
      end

      def normalize_title_signature(title)
        cleaned = title.to_s.downcase.gsub(/[^a-z0-9]+/, ' ').strip
        return nil if cleaned.length <= 12
        return nil if GENERIC_TITLES.include?(cleaned.delete(' '))
        cleaned
      end
    end
  end
end
