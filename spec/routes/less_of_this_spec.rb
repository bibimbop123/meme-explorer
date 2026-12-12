require_relative '../spec_helper'

# Meme Quality Roadmap Phase 3, item 15: POST /api/less-of-this gives viewers
# a correction path that writes a negative subreddit preference.
RSpec.describe 'POST /api/less-of-this' do
  it 'diminishes a valid subreddit for the session' do
    post '/api/less-of-this', { subreddit: 'AdviceAnimals' }.to_json, 'CONTENT_TYPE' => 'application/json'
    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to eq('diminished' => 'adviceanimals')
  end

  it 'rejects invalid subreddit names' do
    post '/api/less-of-this', { subreddit: 'bad sub!' }.to_json, 'CONTENT_TYPE' => 'application/json'
    expect(last_response.status).to eq(400)
    post '/api/less-of-this', { subreddit: '' }.to_json, 'CONTENT_TYPE' => 'application/json'
    expect(last_response.status).to eq(400)
  end

  it 'rejects malformed JSON and non-object bodies' do
    post '/api/less-of-this', 'not json', 'CONTENT_TYPE' => 'application/json'
    expect(last_response.status).to eq(400)
    post '/api/less-of-this', [].to_json, 'CONTENT_TYPE' => 'application/json'
    expect(last_response.status).to eq(400)
  end
end
