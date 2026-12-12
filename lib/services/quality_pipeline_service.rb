# frozen_string_literal: true

# QualityPipelineService - content quality gates for pool candidates.
#
# Referenced by MemePoolManager#quality_filter since mid-2026 but never
# actually implemented (the require was commented out as "file not found"),
# so pipeline_enabled was permanently false and every structurally-valid
# post entered the pool. Implemented Dec 12, 2026 per
# docs/MEME_QUALITY_UX_ROADMAP_2026_12_12.md Phase 0.
#
# Design rule: gates only reject on explicit negative signals (flagged
# NSFW, known-too-small, known-zero-engagement). Missing metadata never
# rejects - availability is probed elsewhere, and fixtures/legacy records
# without these fields must keep passing.
class QualityPipelineService
  # Below this width (when width is known) the meme renders as a blurry
  # thumbnail on modern screens.
  MIN_WIDTH = 250

  # Absolute engagement floor when a like count is known. top?t=week posts
  # from sourced subreddits have hundreds to tens of thousands of ups; a
  # known count below this is dead-on-arrival content.
  MIN_LIKES = 10

  class << self
    def passes_all_gates?(meme)
      return false unless meme.is_a?(Hash)
      return false if flagged_adult?(meme)
      return false if too_small?(meme)
      return false if no_engagement?(meme)

      true
    end

    private

    def flagged_adult?(meme)
      truthy?(meme['over_18']) || truthy?(meme['spoiler'])
    end

    def too_small?(meme)
      width = meme['width']
      width.is_a?(Numeric) && width.positive? && width < MIN_WIDTH
    end

    def no_engagement?(meme)
      likes = meme['likes']
      likes.is_a?(Numeric) && likes < MIN_LIKES
    end

    def truthy?(value)
      value == true || value.to_s == 'true' || value == 1
    end
  end
end
