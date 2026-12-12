require_relative '../spec_helper'
require 'yaml'

# Guards the Dec 12, 2026 subreddit universe cleanup (Meme Quality Roadmap
# Phase 1, items 5-6): duplicates silently double-weight a subreddit during
# sampling, and dead subs waste fetch slots.
RSpec.describe 'data/subreddits.yml' do
  subject(:data) { YAML.load_file(File.join(__dir__, '../../data/subreddits.yml'), aliases: true) }

  let(:tiers) { %w[tier_1 tier_2 tier_3 tier_4 tier_5] }

  it 'has no duplicate subreddits within any tier (case-insensitive)' do
    tiers.each do |tier|
      subs = Array(data[tier]).map { |s| s.to_s.downcase }
      dupes = subs.tally.select { |_, count| count > 1 }.keys
      expect(dupes).to be_empty, "#{tier} contains duplicates: #{dupes.join(', ')}"
    end
  end

  it 'assigns each subreddit to exactly one tier (case-insensitive)' do
    seen = {}
    tiers.each do |tier|
      Array(data[tier]).each do |sub|
        key = sub.to_s.downcase
        expect(seen).not_to have_key(key),
          "#{sub} appears in both #{seen[key]} and #{tier}"
        seen[key] = tier
      end
    end
  end

  it 'keeps popular a subset of the tiered universe (case-insensitive)' do
    tiered = tiers.flat_map { |t| Array(data[t]) }.map { |s| s.to_s.downcase }.uniq
    popular = Array(data['popular']).map { |s| s.to_s.downcase }
    orphans = popular - tiered
    expect(orphans).to be_empty, "popular contains subs not in any tier: #{orphans.join(', ')}"
  end

  it 'has no duplicates in popular (case-insensitive)' do
    popular = Array(data['popular']).map { |s| s.to_s.downcase }
    dupes = popular.tally.select { |_, count| count > 1 }.keys
    expect(dupes).to be_empty, "popular contains duplicates: #{dupes.join(', ')}"
  end

  it 'excludes known-dead or archived subreddits' do
    dead = %w[thanosdidnothingwrong trolling partyparrot expanddong]
    all = tiers.flat_map { |t| Array(data[t]) } + Array(data['popular'])
    listed = all.map { |s| s.to_s.downcase }
    expect(listed & dead).to be_empty
  end

  it 'keeps opt-in non-meme subs out of the default supply (Phase 1, item 7)' do
    opt_in = Array(data['opt_in_non_meme']).map { |s| s.to_s.downcase }
    expect(opt_in).not_to be_empty
    default_supply = (tiers.flat_map { |t| Array(data[t]) } + Array(data['popular']))
      .map { |s| s.to_s.downcase }
    expect(default_supply & opt_in).to be_empty
  end

  it 'keeps known non-meme communities out of the default supply' do
    non_meme = %w[coding badcode foodporn interestingasfuck damnthatsinteresting
      publicfreakout justiceserved cats dogs corgi theonion wtf]
    default_supply = (tiers.flat_map { |t| Array(data[t]) } + Array(data['popular']))
      .map { |s| s.to_s.downcase }
    expect(default_supply & non_meme).to be_empty
  end
end
