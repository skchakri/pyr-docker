require "yaml"
require "shellwords"
require "open3"
require "socket"
require "uri"

class DockerService
  COMPOSE_DIR = Rails.root.join("..").to_s
  COMPOSE_FILE = File.join(COMPOSE_DIR, "docker-compose.yml")
  EXTRA_CLIENTS_FILE = Rails.root.join("config", "extra_clients.yml").to_s
  DEV_LOGINS_FILE = Rails.root.join("config", "dev_logins.yml").to_s
  BRANDS_FILE = Rails.root.join("config", "brands.yml").to_s
  # Compose services kept runnable locally (pyr.sh) but not shown on the dashboard.
  HIDDEN_CLIENTS = %w[partylite].freeze

  # Stopping the dashboard from its own page would kill the server that has to answer,
  # and a restart would never get to its second half.
  OWN_SERVER = "This is the dashboard itself. Stop or restart it where you started it.".freeze

  # Overall wall-clock budget for one concurrent port-probe sweep. Each probe is
  # a bare TCP connect with a 0.4s timeout, run in its own thread; this caps the
  # total wait so a sweep stays well under the controller's response budget no
  # matter how many clients are running.
  PORT_PROBE_BUDGET = 1.0

  class << self
    def clients
      defs = client_definitions
      statuses = container_statuses
      git_info = git_status(defs)
      probes = port_probes(defs, statuses)
      sessions = PtySessionStore.types_by_client

      defs.map do |name, config|
        own = false
        if config[:type] == "process"
          pids = listening_pids(config[:port])
          serving = pids.any?
          state, status = serving ? [ "running", "Up (pid #{pids.first})" ] : [ "exited", "Not running" ]
          own = pids.include?(Process.pid)
        else
          container = statuses[config[:container_name]]
          state  = container&.dig(:state)  || "not_found"
          status = container&.dig(:status) || "Not created"
          # "Up" only means the container exists. For proxied apps (ownsites' web
          # container can be up while its nginx on :8088 is down) that produces a
          # misleading green dot, so probe the port the client actually serves on.
          # The probe runs in the cached, concurrent port_probes sweep below.
          serving = state == "running" ? probes.fetch(name, false) : false
        end

        config.merge(
          group: client_group(config),
          brand: brands[name],
          state: state, status: status, serving: serving,
          own: own,
          sessions: sessions.fetch(name, []),
          # Console, worker and scheduler need one: brand_reel and stl_generator have none here.
          gemfile: File.exist?(File.join(config[:host_path].to_s, "Gemfile")),
          admin_login: dev_login(name, "admin").present?,
          branch: git_info.dig(name, :branch) || "",
          git_dirty: git_info.dig(name, :dirty) || false,
          git_changes: git_info.dig(name, :changed_files) || 0
        )
      end
    end

    def start(name)
      config = client_definitions[name]
      return { success: false, output: "Unknown client" } unless config

      case config[:type]
      when "docker_compose"
        run_compose_in(config[:compose_dir], "up", "-d", *compose_target_args(config))
      when "process"
        pid_file = "/tmp/dashboard_#{name}.pid"
        # Clear any previous run's process group first: when foreman dies on its own
        # (e.g. one Procfile entry exits) it can orphan children like vite's node,
        # which then hold the port and break the next start.
        Open3.capture3("bash", "-c", "kill -TERM -- -$(cat #{pid_file}) 2>/dev/null; sleep 1") if File.exist?(pid_file)
        # setsid runs the app in its own session (pgid == $!) so stop can kill the
        # whole tree; std fds go to /dev/null so this request returns immediately.
        cmd = "cd #{Shellwords.escape(config[:host_path])} && " \
              "{ setsid bash -c #{Shellwords.escape(config[:start_cmd])} </dev/null >/dev/null 2>&1 & echo $! > #{pid_file}; }"
        stdout, stderr, st = Open3.capture3("bash", "-c", cmd)
        { success: st.success?, output: (stdout + stderr).strip }
      else
        run_compose("up", "-d", name)
      end
    end

    def stop(name)
      config = client_definitions[name]
      return { success: false, output: "Unknown client" } unless config
      return { success: false, output: OWN_SERVER } if own_server?(config)

      case config[:type]
      when "docker_compose"
        run_compose_in(config[:compose_dir], "stop", *compose_target_args(config))
      when "process"
        pid_file = "/tmp/dashboard_#{name}.pid"
        if File.exist?(pid_file)
          pid = File.read(pid_file).strip
          stdout, stderr, st = Open3.capture3("bash", "-c", "kill -TERM -- -#{pid} 2>/dev/null || kill #{pid} 2>/dev/null; rm -f #{pid_file}")
          { success: st.success?, output: (stdout + stderr).strip }
        else
          # Try killing by port
          stdout, stderr, st = Open3.capture3("bash", "-c", "fuser -k #{config[:port]}/tcp 2>/dev/null")
          { success: true, output: "Killed process on port #{config[:port]}" }
        end
      else
        run_compose("stop", name)
      end
    end

    def restart(name)
      config = client_definitions[name]
      return { success: false, output: "Unknown client" } unless config
      return { success: false, output: OWN_SERVER } if own_server?(config)

      case config[:type]
      when "docker_compose"
        # Ensure the full stack is up first (creates/starts any missing services such
        # as the nginx proxy that fronts the Access URL), then restart for a clean boot.
        if config[:compose_all]
          run_compose_in(config[:compose_dir], "up", "-d")
          run_compose_in(config[:compose_dir], "restart")
        else
          run_compose_in(config[:compose_dir], "restart", config[:compose_service])
        end
      when "process"
        stop(name)
        sleep 1
        start(name)
      else
        run_compose("restart", name)
      end
    end

    def restart_vite(name)
      config = client_definitions[name]
      return { success: false, output: "Unknown client" } unless config

      service = config[:vite_service]
      return { success: false, output: "No vite service registered for #{name}" } if service.blank?
      return { success: false, output: "Vite restart only supported for docker_compose clients" } unless config[:type] == "docker_compose"

      run_compose_in(config[:compose_dir], "restart", service)
    end

    def logs(name, lines: 200)
      config = client_definitions[name]
      return "" unless config

      case config[:type]
      when "docker_compose"
        stdout, stderr, _st = Open3.capture3(
          "docker", "compose", "logs", "--tail=#{lines}", "--no-color", *compose_target_args(config),
          chdir: config[:compose_dir]
        )
        (stdout + stderr).strip
      when "process"
        file = log_file(name)
        File.exist?(file) ? `tail -n #{lines} #{Shellwords.escape(file)}` : "No log file found at #{file}"
      else
        stdout, stderr, _st = Open3.capture3(
          "docker", "compose", "logs", "--tail=#{lines}", "--no-color", name,
          chdir: COMPOSE_DIR
        )
        (stdout + stderr).strip
      end
    end

    # Log of a `process` app: what its start_cmd writes, or Rails' own log if the app was
    # never started from here. Docker apps log through `docker compose logs`.
    def log_file(name)
      config = client_definitions.fetch(name)
      files  = [ config[:log_file], "log/development.log" ].compact_blank.map { |file| File.expand_path(file, config[:host_path]) }
      files.find { |file| File.exist?(file) } || files.first
    end

    # Status is cached for a few seconds. Call this after a start or stop, so the
    # next poll shows what changed instead of the old state.
    def forget_status
      Rails.cache.delete("dashboard:container_statuses")
      Rails.cache.delete("dashboard:port_probes")
    end

    def valid_client?(name)
      client_definitions.key?(name)
    end

    def client_host_path(name)
      client_definitions.dig(name, :host_path)
    end

    def client_type(name)
      client_definitions.dig(name, :type) || "pyr"
    end

    def container_name(name)
      config = client_definitions[name]
      return config[:container_name] if config && config[:container_name].present?
      "pyr-#{name}"
    end

    def client_port(name)
      client_definitions.dig(name, :port) || "3000"
    end

    # Dev login for a client + role ("user"/"admin") from config/dev_logins.yml.
    # Falls back to the `default` entry; nil when nothing is configured.
    def dev_login(name, role)
      logins = dev_logins
      entry = logins.dig(name.to_s, role.to_s) || logins.dig("default", role.to_s)
      entry&.transform_keys(&:to_sym)
    end

    def compose_dir_for(name)
      client_definitions.dig(name, :compose_dir) || COMPOSE_DIR
    end

    def compose_service_for(name)
      client_definitions.dig(name, :compose_service) || name
    end

    private

    # Tab a card lives under: PYR client checkouts (~/platform/clients/...) are
    # iCentris work; everything else is a personal app. extra_clients.yml can
    # override with an explicit `group:`.
    def client_group(config)
      return config[:group].to_s if config[:group].present?

      config[:host_path].to_s.include?("/platform/clients/") ? "icentris" : "personal"
    end

    # Service arguments for `docker compose` lifecycle commands. When a client sets
    # `compose_all: true`, we operate on the whole compose project (no service filter)
    # so multi-service apps bring up every service — including front proxies like the
    # ownsites nginx container on :8088 that the Access button targets. Otherwise we
    # scope to the single declared service.
    def compose_target_args(config)
      return [] if config[:compose_all]

      [ config[:compose_service] ].compact
    end

    def listening_pids(port)
      out, _st = Open3.capture2("bash", "-c", "lsof -ti tcp:#{port} -sTCP:LISTEN 2>/dev/null")
      out.split.map(&:to_i)
    end

    # Is this app the dashboard that is answering right now?
    def own_server?(config)
      config[:type] == "process" && listening_pids(config[:port]).include?(Process.pid)
    end

    # Is the client actually reachable on the port it serves? For clients with an
    # explicit access_url (e.g. ownsites' nginx on :8088) we probe that port;
    # otherwise the declared PORT. A bare TCP connect distinguishes "serving" from
    # "container up but proxy/app dead" without coupling to any health endpoint.
    def access_responding?(config)
      port = probe_port(config)
      return true if port.nil?

      port_open?("127.0.0.1", port)
    end

    def probe_port(config)
      if config[:access_url].present?
        URI.parse(config[:access_url]).port || config[:port]
      else
        config[:port]
      end
    rescue URI::InvalidURIError
      config[:port]
    end

    def port_open?(host, port, timeout = 0.4)
      return false unless port.to_i.positive?

      Socket.tcp(host, port.to_i, connect_timeout: timeout, &:close)
      true
    rescue Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ETIMEDOUT,
           Errno::ENETUNREACH, Errno::EADDRNOTAVAIL, SocketError, IOError
      false
    end

    # Cached briefly: branch + working-tree dirtiness change rarely, but resolving
    # them forks a `git` per client on every status poll. Rails.cache (MemoryStore
    # in dev) collapses that to one sweep per few seconds, without the cross-request
    # staleness that made class-level memoization of definitions a bug. Both forks
    # live inside this one cached sweep, so the dirty flag adds no extra poll.
    def git_status(defs)
      Rails.cache.fetch("dashboard:git_status", expires_in: 3.seconds) do
        info = {}
        defs.each do |name, config|
          path = config[:host_path]
          next unless path && File.directory?(path)

          # rev-parse --abbrev-ref is robust on detached HEAD (yields "HEAD") and
          # avoids fragile `--branch` header parsing. status --porcelain counts
          # every change including untracked (`??`) — what a solo dev wants to see
          # before switching branches.
          branch, _bst = Open3.capture2("git", "-C", path, "rev-parse", "--abbrev-ref", "HEAD")
          porcelain, _sst = Open3.capture2("git", "-C", path, "status", "--porcelain")
          changed = porcelain.lines.count
          info[name] = { branch: branch.strip, dirty: changed.positive?, changed_files: changed }
        rescue => e
          Rails.logger.debug("Git status failed for #{name}: #{e.message}")
          info[name] = { branch: "", dirty: false, changed_files: 0 }
        end
        info
      end
    end

    def client_definitions
      pyr_client_definitions.merge(extra_client_definitions).except(*HIDDEN_CLIENTS)
    end

    def pyr_client_definitions
      raw = File.read(COMPOSE_FILE)
      compose = YAML.safe_load(raw, aliases: true)
      clients = {}

      (compose["services"] || {}).each do |name, service|
        env = service["environment"] || {}
        port = env["PORT"] || "3000"
        container = service["container_name"] || "pyr-#{name}"

        host_path = nil
        (service["volumes"] || []).each do |vol|
          if vol.is_a?(String) && vol.include?("/platform/")
            host_path = vol.split(":").first
            break
          end
        end

        clients[name] = {
          name: name,
          container_name: container,
          port: port,
          host_path: host_path || "/home/kalyan/platform/clients/#{name}/pyr",
          database: env["DATABASE_NAME"] || "",
          redis_url: env["REDIS_URL"] || "",
          type: "pyr"
        }
      end

      clients
    end

    # Card branding (logo + colours) per client from config/brands.yml.
    def brands
      return {} unless File.exist?(BRANDS_FILE)

      YAML.safe_load(File.read(BRANDS_FILE)) || {}
    rescue => e
      Rails.logger.error("Failed to load brands.yml: #{e.message}")
      {}
    end

    def dev_logins
      return {} unless File.exist?(DEV_LOGINS_FILE)

      YAML.safe_load(File.read(DEV_LOGINS_FILE)) || {}
    rescue => e
      Rails.logger.error("Failed to load dev_logins.yml: #{e.message}")
      {}
    end

    def extra_client_definitions
      return {} unless File.exist?(EXTRA_CLIENTS_FILE)

      raw = YAML.safe_load(File.read(EXTRA_CLIENTS_FILE)) || {}
      raw.transform_values { |v| v.transform_keys(&:to_sym) }
    rescue => e
      Rails.logger.error("Failed to load extra_clients.yml: #{e.message}")
      {}
    end

    # Cached briefly (see git_status): a single `docker ps` per few seconds is
    # plenty for a status board and keeps fast poll intervals from shelling out
    # on every tick. Status lags an action by at most the TTL.
    def container_statuses
      Rails.cache.fetch("dashboard:container_statuses", expires_in: 3.seconds) do
        output, _status = Open3.capture2(
          "docker", "ps", "-a",
          "--format", '{{.Names}}\t{{.Status}}\t{{.State}}'
        )

        containers = {}
        output.strip.split("\n").each do |line|
          next if line.empty?
          parts = line.split("\t")
          containers[parts[0]] = { status: parts[1], state: parts[2] }
        end
        containers
      rescue => e
        Rails.logger.error("Docker status failed: #{e.message}")
        {}
      end
    end

    # Cached, concurrent port-probe sweep (mirrors container_statuses/git_status).
    # For every running, non-`process` client we open a bare TCP connect to the
    # port it actually serves on. Done inline + sequentially in #clients this cost
    # ~0.4s per running client, so a dozen clients blocked the Puma thread for
    # several seconds on every 8s poll. Here each probe runs in its own thread and
    # the whole sweep is bounded by a single monotonic deadline, so a cold sweep
    # costs ~one connect-timeout instead of N of them; the 3s TTL means warm polls
    # return instantly. Returns a hash keyed per client name => "is it serving".
    def port_probes(defs, statuses)
      Rails.cache.fetch("dashboard:port_probes", expires_in: 3.seconds) do
        threads = defs.filter_map do |name, config|
          next if config[:type] == "process"
          next unless statuses[config[:container_name]]&.dig(:state) == "running"

          [ name, Thread.new { probe_serving(config) } ]
        end

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + PORT_PROBE_BUDGET
        threads.each_with_object({}) do |(name, thread), results|
          remaining = [ deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0 ].max
          # A probe that outlives the budget is recorded as "not serving" rather
          # than stalling the sweep; its thread self-terminates within one
          # connect-timeout, so there's nothing to kill.
          results[name] = thread.join(remaining) ? thread.value : false
        end
      rescue => e
        Rails.logger.error("Port probe sweep failed: #{e.message}")
        {}
      end
    end

    # Probe one client in a worker thread. access_responding? is already fully
    # guarded (probe_port/port_open? rescue their own errors), but we belt-and-
    # suspenders here so an unexpected failure resolves to "not serving" instead
    # of tearing down the whole sweep when join later calls thread.value.
    def probe_serving(config)
      access_responding?(config)
    rescue => e
      Rails.logger.debug("Port probe failed for #{config[:name]}: #{e.message}")
      false
    end

    def run_compose(*args)
      stdout, stderr, status = Open3.capture3(
        "docker", "compose", *args,
        chdir: COMPOSE_DIR
      )
      { success: status.success?, output: (stdout + stderr).strip }
    end

    def run_compose_in(dir, *args)
      stdout, stderr, status = Open3.capture3(
        "docker", "compose", *args,
        chdir: dir
      )
      { success: status.success?, output: (stdout + stderr).strip }
    end
  end
end
