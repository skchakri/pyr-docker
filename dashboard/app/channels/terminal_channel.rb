class TerminalChannel < ApplicationCable::Channel
  # Whitelists for Claude CLI flag values — anything not listed is dropped
  # before we interpolate into a shell command.
  # The model names are Claude Code's aliases, which always mean the newest version.
  CLAUDE_MODELS  = %w[fable opus sonnet haiku].freeze
  CLAUDE_EFFORTS = %w[low medium high xhigh max].freeze

  def subscribed
    @client = params[:client]
    @type   = params[:type]
    @key    = "#{@client}__#{@type}"
    return refuse("Unknown client: #{@client}") unless DockerService.valid_client?(@client)

    @session = PtySessionStore.find(@key)&.attach(method(:transmit))
    return if @session

    # The page had a session here, but it ended while the page was away. Say so instead of
    # starting a new one: that would wipe the old output from the screen.
    params[:resume] ? transmit({ exited: true }) : start_session
  end

  def receive(data)
    if data["type"] == "resize"
      @session&.resize(data["cols"].to_i, data["rows"].to_i)
    elsif data["type"] == "kill"
      @session&.stop
    elsif data["input"]
      @session&.write(data["input"])
    end
  end

  def unsubscribed
    @session&.detach(method(:transmit)) # the program goes on
  end

  private

  def refuse(reason)
    transmit({ error: reason })
    reject
  end

  # Build "--model X --effort Y" from subscribe params, after whitelisting.
  # "default" (or anything unrecognized) means: don't pass that flag.
  def claude_flags
    parts = []
    model = params[:model].to_s
    if CLAUDE_MODELS.include?(model)
      parts << "--model #{Shellwords.escape(model)}"
    end
    effort = params[:effort].to_s
    if CLAUDE_EFFORTS.include?(effort)
      parts << "--effort #{Shellwords.escape(effort)}"
    end
    parts.empty? ? "" : " #{parts.join(' ')}"
  end

  # Apps on the host each have their own Ruby, named in .ruby-version.
  def with_app_ruby(host_path, command)
    "cd #{Shellwords.escape(host_path)} && ~/.rvm/bin/rvm in . do #{command}"
  end

  def start_session
    return refuse("Unknown terminal type: #{@type}") unless (command = command_line)

    @session = PtySession.new(command, page: method(:transmit), cols: (params[:cols] || 120).to_i, rows: (params[:rows] || 30).to_i)
    PtySessionStore.add(@key, @session)
  rescue => e
    transmit({ error: "The terminal didn't start: #{e.message}", exited: true })
  end

  def command_line
    container   = DockerService.container_name(@client)
    host_path   = DockerService.client_host_path(@client)
    type        = DockerService.client_type(@client)
    compose_dir = DockerService.compose_dir_for(@client)
    compose_svc = DockerService.compose_service_for(@client)
    uses_docker = type == "pyr" || type == "docker_compose"

    case @type
    when "console"
      uses_docker ? "docker exec -it #{Shellwords.escape(container)} bundle exec rails console"
                  : with_app_ruby(host_path, "bundle exec rails console")
    when "bash"
      uses_docker ? "docker exec -it #{Shellwords.escape(container)} bash"
                  : "cd #{Shellwords.escape(host_path)} && PS1='#{@client} \\w\\$ ' exec bash"
    when "terminal"
      "cd #{Shellwords.escape(host_path)} && PS1='#{@client} \\w\\$ ' exec bash"
    when "claude"
      flags = claude_flags
      "cd #{Shellwords.escape(host_path)} && exec claude#{flags}"
    when "logs"
      if uses_docker
        "cd #{Shellwords.escape(compose_dir)} && docker compose logs -f --tail=100 #{Shellwords.escape(compose_svc)}"
      else
        "tail -n 100 -F #{Shellwords.escape(DockerService.log_file(@client))}"
      end
    when "worker"
      uses_docker ? "docker exec -it #{Shellwords.escape(container)} bundle exec rake resque:work"
                  : with_app_ruby(host_path, "bundle exec rake resque:work")
    when "scheduler"
      uses_docker ? "docker exec -it #{Shellwords.escape(container)} bundle exec rake resque:scheduler"
                  : with_app_ruby(host_path, "bundle exec rake resque:scheduler")
    end
  end
end
