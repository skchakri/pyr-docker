# Plan usage for the meters in the header.
#
# Claude Code gives these numbers to its status line script and nowhere else.
# bin/save-claude-usage keeps the newest copy in tmp/, and this reads it. So they are
# as fresh as the last answer in any Claude session on this machine.
class ClaudeUsageService
  FILE = Rails.root.join("tmp/claude_usage.json")

  class << self
    def fetch
      data = JSON.parse(FILE.read)
      limits = data.fetch("rate_limits")
      { session: window(limits["five_hour"]), week: window(limits["seven_day"]), saved_at: data["saved_at"] }
    rescue Errno::ENOENT
      { error: "not_set_up", script: Rails.root.join("bin/save-claude-usage").to_s }
    rescue JSON::ParserError, KeyError => e
      Rails.logger.warn("[ClaudeUsageService] #{FILE}: #{e.message}")
      { error: "unreadable" }
    end

    private

    # A window that has reset since the last copy says nothing about now.
    def window(limit)
      return if limit.nil? || limit["resets_at"].to_i <= Time.now.to_i

      { percent: limit["used_percentage"].to_f.round, reset_at: limit["resets_at"].to_i }
    end
  end
end
