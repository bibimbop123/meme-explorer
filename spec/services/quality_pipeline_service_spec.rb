require_relative '../spec_helper'
require_relative '../../lib/services/quality_pipeline_service'

RSpec.describe QualityPipelineService do
  def passes?(meme)
    described_class.passes_all_gates?(meme)
  end

  let(:good_meme) do
    { 'url' => 'https://i.redd.it/x.jpg', 'title' => 'Good', 'subreddit' => 'memes',
      'likes' => 4_200, 'width' => 1080 }
  end

  it 'accepts a typical high-engagement meme' do
    expect(passes?(good_meme)).to be(true)
  end

  it 'rejects non-hash input' do
    expect(passes?(nil)).to be(false)
    expect(passes?('not a meme')).to be(false)
  end

  it 'rejects over_18-flagged memes' do
    expect(passes?(good_meme.merge('over_18' => true))).to be(false)
    expect(passes?(good_meme.merge('over_18' => 'true'))).to be(false)
  end

  it 'rejects spoiler-flagged memes' do
    expect(passes?(good_meme.merge('spoiler' => true))).to be(false)
  end

  it 'does not reject when the flags are absent or false' do
    expect(passes?(good_meme.merge('over_18' => false, 'spoiler' => false))).to be(true)
    expect(passes?({ 'url' => 'https://i.redd.it/x.jpg' })).to be(true)
  end

  it 'rejects known-too-small images' do
    expect(passes?(good_meme.merge('width' => 120))).to be(false)
  end

  it 'does not reject when width is unknown' do
    meme = good_meme.dup
    meme.delete('width')
    expect(passes?(meme)).to be(true)
  end

  it 'rejects known-zero/low engagement' do
    expect(passes?(good_meme.merge('likes' => 0))).to be(false)
    expect(passes?(good_meme.merge('likes' => QualityPipelineService::MIN_LIKES - 1))).to be(false)
  end

  it 'accepts engagement at the floor' do
    expect(passes?(good_meme.merge('likes' => QualityPipelineService::MIN_LIKES))).to be(true)
  end

  it 'does not reject when likes are unknown (legacy/fixture records)' do
    expect(passes?({ 'url' => '/candidate.jpg', 'title' => 'Candidate', 'subreddit' => 'cats' })).to be(true)
  end
end
