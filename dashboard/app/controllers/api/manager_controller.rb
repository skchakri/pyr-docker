# frozen_string_literal: true

require "open3"

module Api
  # Skills, plugins and MCP servers of the Claude Code installation on this machine.
  # Reads Claude's own files. Changes go through the `claude` command where it has one,
  # because running Claude sessions write to the same files.
  class ManagerController < ApplicationController
    CLAUDE_DIR    = Pathname.new(Dir.home) / ".claude"
    SETTINGS_FILE = CLAUDE_DIR / "settings.json"
    SKILLS_DIR    = CLAUDE_DIR / "skills"
    MCP_FILE      = Pathname.new(Dir.home) / ".claude.json" # Claude ignores mcpServers in settings.json

    # Claude Code downloads the skills from claude.ai into this folder and looks after it.
    # https://code.claude.com/docs/en/skills
    SYNCED = "synced"

    PLUGIN_ID = /\A[\w.-]+@[\w.-]+\z/
    MCP_NAME  = /\A\w[\w-]*\z/

    # GET /api/manager/state
    def state
      render json: { skills: read_skills, synced_skills: SKILLS_DIR.glob("#{SYNCED}/*/*/SKILL.md").size,
                     plugins: read_plugins, mcps: read_mcps }
    end

    # POST /api/manager/skills/install  { repo: "owner/repo" }
    def skills_install
      repo = params[:repo].to_s.strip
      return render_error("Enter a GitHub repository.") if repo.blank?

      if repo.start_with?("http")
        url  = repo.end_with?(".git") ? repo : "#{repo}.git"
        name = url.delete_suffix(".git").split("/").last
      elsif repo.include?("/")
        parts = repo.split("/")
        name  = parts.last
        url   = "https://github.com/#{parts.first(2).join('/')}.git"
      else
        return render_error("Enter owner/repo or a full GitHub address.")
      end

      dest = SKILLS_DIR / name
      return render_error("Claude Code needs the name #{SYNCED} for itself.") if name.casecmp?(SYNCED)
      return render_error("There is already a skill called #{name}.") if dest.exist?

      SKILLS_DIR.mkpath
      # Without the setting git asks for a password on the server's terminal and never returns.
      if system({ "GIT_TERMINAL_PROMPT" => "0" }, "git", "clone", "--depth=1", "--", url, dest.to_s)
        render json: { ok: true, message: "Installed #{name}." }
      else
        render_error("Couldn't copy #{url}. Check that the repository exists and is public.")
      end
    end

    # POST /api/manager/skills/remove  { name: "skill-name" }
    def skills_remove
      name = params[:name].to_s.strip
      return render_error("That isn't a skill name.") if name.blank? || name.include?("/") || name.start_with?(".")
      return render_error("Turn these skills off on claude.ai.") if name.casecmp?(SYNCED)

      dest = SKILLS_DIR / name
      return render_error("There is no skill called #{name}.") unless dest.exist?

      FileUtils.rm_rf(dest)
      render json: { ok: true, message: "Deleted #{name}." }
    end

    # POST /api/manager/plugins/add  { id: "name@marketplace" }
    def plugins_add
      change_plugin("install", "Installed")
    end

    # POST /api/manager/plugins/toggle  { id:, enabled: }
    def plugins_toggle
      on = ActiveModel::Type::Boolean.new.cast(params[:enabled])
      change_plugin(on ? "enable" : "disable", on ? "Turned on" : "Turned off")
    end

    # POST /api/manager/plugins/remove  { id: }
    def plugins_remove
      change_plugin("uninstall", "Removed")
    end

    # POST /api/manager/mcp/add  { name:, config: { type:, command:, args: [] } or { type:, url: } }
    def mcp_add
      name = params[:name].to_s.strip
      return render_error("Use letters, numbers, - and _ for the name.") unless name.match?(MCP_NAME)

      config = params.fetch(:config, {}).permit(:type, :command, :url, args: []).to_h
      run_claude("Added #{name}.", "mcp", "add-json", "--scope", "user", name, config.to_json)
    end

    # POST /api/manager/mcp/remove  { name: }
    def mcp_remove
      name = params[:name].to_s.strip
      return render_error("That isn't a server name.") unless name.match?(MCP_NAME)

      run_claude("Removed #{name}.", "mcp", "remove", "--scope", "user", name)
    end

    private

    def change_plugin(command, done)
      id = params[:id].to_s.strip
      return render_error("Enter the plugin as name@marketplace.") unless id.match?(PLUGIN_ID)

      run_claude("#{done} #{id}.", "plugin", command, "--scope", "user", id)
    end

    def run_claude(message, *args)
      output, status = Open3.capture2e(ShellEnvironment.for_programs, "claude", *args, stdin_data: "")
      return render json: { ok: true, message: message } if status.success?

      render_error(output.gsub(/\e\[[\d;]*m/, "").split("✘").last.squish.presence || "Claude Code couldn't do that.")
    rescue Errno::ENOENT
      render_error("There is no claude command in your shell's PATH.")
    end

    def read_json(file)
      JSON.parse(file.read)
    rescue Errno::ENOENT, JSON::ParserError
      {}
    end

    def read_skills
      return [] unless SKILLS_DIR.exist?

      SKILLS_DIR.children.select(&:directory?).sort.filter_map do |dir|
        name = dir.basename.to_s
        next if name.start_with?(".") || name.casecmp?(SYNCED)

        { name: name, description: skill_description(dir / "SKILL.md") }
      end
    end

    # The `description` from the front matter of SKILL.md, or nil without that file:
    # Claude doesn't load such a folder.
    def skill_description(file)
      return unless file.file?

      front  = file.read(encoding: "utf-8").scrub[/\A---\s*\n(.*?)\n---/m, 1].to_s
      fields = begin
        YAML.safe_load(front)
      rescue Psych::Exception
        nil # often unquoted text with a colon in it, which isn't YAML
      end
      text = fields.is_a?(Hash) ? fields["description"] : front[/^description:\s*(.+)$/, 1]
      text.to_s.squish.truncate(200)
    end

    def read_plugins
      read_json(SETTINGS_FILE).fetch("enabledPlugins", {}).sort.map { |id, enabled| { id: id, enabled: enabled } }
    end

    # Without env and headers: they hold keys.
    def read_mcps
      read_json(MCP_FILE).fetch("mcpServers", {}).sort.map do |name, config|
        { name: name, config: config.slice("type", "command", "args", "url") }
      end
    end

    def render_error(message)
      render json: { ok: false, error: message }, status: :unprocessable_entity
    end
  end
end
