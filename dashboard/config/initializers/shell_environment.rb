# Asks the shell in the background, so that the first terminal doesn't wait for it.
Rails.application.config.after_initialize do
  if defined?(Rails::Server)
    environment = ShellEnvironment
    Thread.new { environment.variables }
  end
end
