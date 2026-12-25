module Api
  class ClaudeController < ApplicationController
    # The page must not show an empty list then, or say that the prompts are deleted.
    rescue_from Redis::BaseError do |error|
      Rails.logger.warn("[ClaudePromptHistory] #{error.class}: #{error.message}")
      render json: { error: "Redis doesn't answer. It stores this list, so start it and try again." }, status: :service_unavailable
    end

    def usage
      render json: ClaudeUsageService.fetch
    end

    def history_index
      client = params[:client].to_s
      unless DockerService.valid_client?(client)
        return render json: { error: "Unknown client" }, status: :not_found
      end

      limit = (params[:limit] || 100).to_i
      render json: {
        client:  client,
        count:   ClaudePromptHistoryService.count(client: client),
        entries: ClaudePromptHistoryService.list(client: client, limit: limit)
      }
    end

    def history_create
      client = params[:client].to_s
      text   = params[:text].to_s
      source = params[:source].presence || "keyboard"

      unless DockerService.valid_client?(client)
        return render json: { error: "Unknown client" }, status: :not_found
      end
      if text.strip.empty?
        return render json: { error: "empty" }, status: :unprocessable_entity
      end

      ok = ClaudePromptHistoryService.add(client: client, text: text, source: source)
      render json: { success: ok }
    end

    def history_destroy
      client = params[:client].to_s
      unless DockerService.valid_client?(client)
        return render json: { error: "Unknown client" }, status: :not_found
      end
      ClaudePromptHistoryService.clear(client: client)
      render json: { success: true }
    end
  end
end
