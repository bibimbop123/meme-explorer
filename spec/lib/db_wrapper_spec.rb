# frozen_string_literal: true

require 'spec_helper'

# db/setup.rb's DBWrapper - the hand-rolled PG connection-pool wrapper every
# query in the app goes through. Coverage here is deliberately narrow: the
# Dec 5, 2026 audit's Phase 1.1 finding (see
# docs/LINUS_AUDIT_ROADMAP_2026_12_05.md).
RSpec.describe 'DBWrapper#last_insert_row_id' do
  # The removed no-arg legacy form ran `SELECT lastval()` on a possibly
  # DIFFERENT pooled connection than the INSERT - lastval() is per-session
  # in PostgreSQL, so under concurrency it could return another sequence's
  # value or raise. The sql+RETURNING form is immune by construction
  # (single statement, single connection); this spec proves the caller-
  # visible contract holds under real concurrency.
  it 'returns the correct, distinct id for each of several concurrent inserts' do
    hashed = BCrypt::Password.create('testpass123')
    threads = 8.times.map do |i|
      Thread.new do
        DB.last_insert_row_id(
          'INSERT INTO users (email, password_hash) VALUES (?, ?)',
          ["dbwrapper_concurrent_#{i}@example.com", hashed]
        )
      end
    end
    ids = threads.map(&:value)

    expect(ids).to all(be_a(Integer))
    expect(ids.uniq.size).to eq(8)
    # Every returned id must belong to the row its own thread inserted -
    # not merely be "some valid id" (the exact failure mode of the old
    # cross-connection lastval() race).
    ids.each_with_index do |id, i|
      email = DB.get_first_value('SELECT email FROM users WHERE id = ?', [id])
      expect(email).to eq("dbwrapper_concurrent_#{i}@example.com")
    end
  end

  it 'requires the sql argument (legacy no-arg form removed)' do
    expect { DB.last_insert_row_id }.to raise_error(ArgumentError)
  end
end
