require "securerandom"
require "timeout"

# The environment for programs in the terminals: what the person's own shell sets up when they
# open a terminal window. The dashboard's own environment is wrong for them:
#   PATH            as a service it lacks ~/.local/bin (claude) and nvm (Claude's MCP servers)
#   RAILS_ENV       would run another app's tests in that app's development database
#   BUNDLE_GEMFILE  would load the dashboard's gems into other apps
class ShellEnvironment
  KEPT       = /\A(HOME|USER|LOGNAME|SHELL|LANG|LC_\w+|XDG_\w+|DISPLAY|WAYLAND_DISPLAY|XAUTHORITY|SSH_AUTH_SOCK|DBUS_SESSION_BUS_ADDRESS)\z/
  BASE_PATH  = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"
  TIME_LIMIT = 20 # seconds
  TERMINAL   = { "TERM" => "xterm-256color", "COLORTERM" => "truecolor" }.freeze # what xterm.js can show

  @mutex = Mutex.new

  class << self
    # For spawn. nil removes a variable, so nothing of the dashboard's own is left.
    def for_programs
      ENV.keys.to_h { |name| [ name, nil ] }.merge(variables, TERMINAL)
    end

    # Asks the shell once, because starting it can take seconds. After a change in the shell's
    # settings the dashboard needs a restart.
    def variables
      @mutex.synchronize { Rails.configuration.x.shell_environment ||= ask_shell || fallback }
    end

    private

    def basics
      ENV.select { |name, _| name.match?(KEPT) }.merge("PATH" => BASE_PATH)
    end

    def fallback
      Rails.logger.warn("[ShellEnvironment] Your shell didn't answer. The terminals get a basic PATH.")
      basics.merge("PATH" => "#{Dir.home}/.local/bin:#{BASE_PATH}")
    end

    # In a session of its own (setsid), so that it can't take over the terminal of `bin/dev`.
    def ask_shell
      mark = SecureRandom.hex
      reader, writer = IO.pipe(binmode: true) # a variable can hold any bytes
      pid = spawn(basics, "setsid", ENV["SHELL"].presence || "/bin/bash", "-lic", "echo #{mark}; env -0; echo #{mark}",
                  unsetenv_others: true, in: File::NULL, out: writer, err: File::NULL)
      reaper = Process.detach(pid)
      writer.close
      Timeout.timeout(TIME_LIMIT) do
        reader.readline("#{mark}\n") # skips what the shell's own files print
        reader.readline("#{mark}\n").chomp("#{mark}\n").split("\0").to_h { |pair| pair.split("=", 2) }
      end
    rescue Timeout::Error, SystemCallError, EOFError
      nil
    ensure
      reader&.close
      # It ends by itself after the answer. If it hangs, it goes with all that it has started.
      Process.kill("KILL", -pid) rescue nil if reaper && !reaper.join(1)
    end
  end
end
