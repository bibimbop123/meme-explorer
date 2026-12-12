require_relative '../spec_helper'
require_relative '../../lib/services/meme_pool_manager'
require_relative '../../lib/helpers/reddit_media_helpers'

# Specs for docs/MEME_QUALITY_UX_ROADMAP_2026_12_12.md behaviors.
RSpec.describe 'Meme Quality Roadmap (Dec 12, 2026)' do
  describe 'extract_image_url video misclassification fix (Phase 0, item 3)' do
    let(:helper) { Class.new { include RedditMediaHelpers }.new }

    it 'no longer accepts mp4 URLs as images' do
      expect(helper.extract_image_url('url' => 'https://v.redd.it/abc/mp4.mp4')).to be_nil
    end

    it 'no longer accepts gifv URLs as images' do
      expect(helper.extract_image_url('url' => 'https://i.imgur.com/abc.gifv')).to be_nil
    end

    it 'still accepts plain image and gif URLs' do
      expect(helper.extract_image_url('url' => 'https://i.redd.it/x.jpg')).to eq('https://i.redd.it/x.jpg')
      expect(helper.extract_image_url('url' => 'https://i.redd.it/x.gif')).to eq('https://i.redd.it/x.gif')
    end
  end

  describe 'categorize_by_tier trending threshold (Phase 1, item 8)' do
    def meme(sub, likes)
      { 'subreddit' => sub, 'likes' => likes, 'url' => "https://i.redd.it/#{sub}#{likes}.jpg", 'title' => 't' }
    end

    it 'classifies only top-decile engagement as trending, not every post over 50 likes' do
      # 20 memes, likes 100..2000 in steps of 100 - every one of these would
      # have been "trending" under the old likes >= 50 rule.
      batch = (1..20).map { |i| meme('memes', i * 100) }
      trending = MemePoolManager.send(:categorize_by_tier, batch)[:trending]
      expect(trending.size).to be <= 3
      expect(trending.map { |m| m['likes'] }).to include(2000)
      expect(trending.map { |m| m['likes'] }).not_to include(100)
    end

    it 'falls back to a real engagement bar for small batches' do
      batch = [meme('memes', 60), meme('dankmemes', 40)]
      expect(MemePoolManager.send(:categorize_by_tier, batch)[:trending]).to eq([])
    end

    it 'still fills fresh from tier 1 and random from everything' do
      batch = [meme('memes', 10_000), meme('aww', 5)]
      result = MemePoolManager.send(:categorize_by_tier, batch)
      expect(result[:fresh].size).to eq(1)
      expect(result[:random].size).to eq(2)
    end
  end

  describe 'pool quality filter with the real pipeline (Phase 0, items 1-2)' do
    it 'rejects over_18 candidates at the pool gate' do
      nsfw = { 'url' => 'https://i.redd.it/n.jpg', 'title' => 'x', 'subreddit' => 'WTF',
               'likes' => 500, 'over_18' => true }
      sfw = nsfw.merge('url' => 'https://i.redd.it/s.jpg', 'over_18' => false)
      expect(MemePoolManager.send(:quality_filter, [nsfw, sfw])).to eq([sfw])
    end

    it 'rejects zero-engagement candidates when likes are known' do
      dead_post = { 'url' => 'https://i.redd.it/d.jpg', 'title' => 'x', 'subreddit' => 'memes', 'likes' => 0 }
      expect(MemePoolManager.send(:quality_filter, [dead_post])).to eq([])
    end
  end

  describe 'fetch-window rotation (Phase 2, item 11)' do
    it 'only ever uses day or week windows' do
      fetcher = RedditFetcherService.new(auth_strategy: :static)
      windows = 50.times.map { fetcher.send(:listing_window) }.uniq
      expect(windows - %w[day week]).to eq([])
      expect(windows).to include('day') # weighted 2/3 - 50 draws must include it
    end
  end

  describe 'pool availability probe (Phase 2, item 10)' do
    let(:alive) { { 'url' => 'https://i.redd.it/alive.jpg', 'title' => 'a', 'subreddit' => 'memes' } }
    let(:dead) { { 'url' => 'https://i.redd.it/dead.jpg', 'title' => 'd', 'subreddit' => 'memes' } }
    let(:local) { { 'url' => '/images/funny1.jpeg', 'title' => 'l', 'subreddit' => 'memes' } }

    before do
      allow(MemePoolManager).to receive(:get_current_pool).and_return([alive, dead, local])
    end

    it 'retires only definitive failures and keeps alive/unknown/local entries' do
      allow(MemePoolManager).to receive(:probe_url_status) do |url|
        url == dead['url'] ? :dead : :alive
      end
      expect(MemePoolManager).to receive(:remove_from_pool).with([dead['url']]).and_return(1)
      outcome = MemePoolManager.send(:probe_pool_availability!)
      expect(outcome).to eq(probed: 2, retired: 1, unknown: 0)
    end

    it 'retires nothing when every probe is unknown (e.g. network blocked)' do
      allow(MemePoolManager).to receive(:probe_url_status).and_return(:unknown)
      expect(MemePoolManager).not_to receive(:remove_from_pool)
      outcome = MemePoolManager.send(:probe_pool_availability!)
      expect(outcome).to eq(probed: 2, retired: 0, unknown: 2)
    end

    it 'classifies 403/404/410 as dead, 2xx/3xx as alive, everything else unknown' do
      checker = -> { MemePoolManager.send(:probe_url_status, 'https://i.redd.it/x.jpg') }
      stub_request(:head, 'https://i.redd.it/x.jpg').to_return(status: 404)
      expect(checker.call).to eq(:dead)
      stub_request(:head, 'https://i.redd.it/x.jpg').to_return(status: 200)
      expect(checker.call).to eq(:alive)
      stub_request(:head, 'https://i.redd.it/x.jpg').to_return(status: 500)
      expect(checker.call).to eq(:unknown)
      stub_request(:head, 'https://i.redd.it/x.jpg').to_timeout
      expect(checker.call).to eq(:unknown)
    end

    it 'returns zero counts for an empty or all-local pool' do
      allow(MemePoolManager).to receive(:get_current_pool).and_return([local])
      expect(MemePoolManager.send(:probe_pool_availability!)).to eq(probed: 0, retired: 0, unknown: 0)
    end
  end

  describe 'dedupe_reposts (Phase 2, item 9)' do
    def repost(url:, title:, likes: 100, post_id: nil)
      m = { 'url' => url, 'title' => title, 'subreddit' => 'memes', 'likes' => likes }
      m['reddit_post_id'] = post_id if post_id
      m
    end

    it 'collapses the same normalized title at different CDN URLs, keeping the higher-engagement copy' do
      original = repost(url: 'https://i.redd.it/a.jpg', title: 'When the code works first try', likes: 50)
      reupload = repost(url: 'https://i.imgur.com/b.jpg', title: 'When the code works first try!', likes: 900)
      result = MemePoolManager.send(:dedupe_reposts, [original, reupload])
      expect(result).to eq([reupload])
    end

    it 'collapses duplicate reddit post ids' do
      a = repost(url: 'https://i.redd.it/a.jpg', title: 'Title one is long enough', post_id: 'abc123')
      b = repost(url: 'https://i.redd.it/b.jpg', title: 'Title two is long enough', post_id: 'abc123')
      expect(MemePoolManager.send(:dedupe_reposts, [a, b]).size).to eq(1)
    end

    it 'does not collapse short generic titles' do
      a = repost(url: 'https://i.redd.it/a.jpg', title: 'me irl')
      b = repost(url: 'https://i.redd.it/b.jpg', title: 'me irl')
      expect(MemePoolManager.send(:dedupe_reposts, [a, b]).size).to eq(2)
    end

    it 'keeps distinct memes untouched' do
      a = repost(url: 'https://i.redd.it/a.jpg', title: 'A perfectly distinct long title')
      b = repost(url: 'https://i.redd.it/b.jpg', title: 'Another perfectly distinct long title')
      expect(MemePoolManager.send(:dedupe_reposts, [a, b])).to match_array([a, b])
    end
  end

  describe 'taste rebalance: exploration bonus (Dec 12, 2026)' do
    it 'boosts subreddits outside the recent window' do
      pool = [
        { 'url' => '/seen.jpg', 'subreddit' => 'memes' },
        { 'url' => '/novel.jpg', 'subreddit' => 'suspiciouslyspecific' }
      ]
      # Equal base scores; the novel community's 1.3x lift means a 0.6 draw
      # still lands on it once the other community is in the recent window.
      allow(MemeExplorer::SimpleMemeSelector).to receive(:rand).and_return(0.6)
      picked = MemeExplorer::SimpleMemeSelector.send(:weighted_sample, pool, {},
        last_subreddit: nil, recent_subreddits: ['memes'])
      expect(picked['url']).to eq('/novel.jpg')
    end

    it 'is a uniform no-op when the recent window is empty' do
      pool = [
        { 'url' => '/first.jpg', 'subreddit' => 'memes' },
        { 'url' => '/second.jpg', 'subreddit' => 'dankmemes' }
      ]
      allow(MemeExplorer::SimpleMemeSelector).to receive(:rand).and_return(0.4)
      picked = MemeExplorer::SimpleMemeSelector.send(:weighted_sample, pool, {},
        last_subreddit: nil, recent_subreddits: nil)
      expect(picked['url']).to eq('/first.jpg')
    end
  end

  describe 'diminished subreddits in selection (Phase 3, item 15)' do
    it 'applies a 0.15 preference weight to diminished subreddits' do
      pool = [{ 'url' => '/a.jpg', 'subreddit' => 'memes', 'title' => 'a' },
              { 'url' => '/b.jpg', 'subreddit' => 'cats', 'title' => 'b' }]
      captured = nil
      allow(MemeExplorer::SimpleMemeSelector).to receive(:weighted_sample) do |_, prefs, **_|
        captured = prefs
        pool.first
      end
      session_id = "roadmap_diminish_#{SecureRandom.hex(4)}"
      MemeExplorer::SimpleMemeSelector.select(pool, session_id, diminished_subreddits: ['Cats'])
      expect(captured['cats']).to eq(0.15)
    ensure
      MemeExplorer::ViewingHistoryService.clear_history(session_id) if session_id
    end
  end
end
