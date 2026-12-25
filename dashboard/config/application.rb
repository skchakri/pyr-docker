require_relative "boot"

require "rails"
# Pick the frameworks you want:
require "active_model/railtie"
require "active_job/railtie"
# require "active_record/railtie"
# require "active_storage/engine"
require "action_controller/railtie"
# require "action_mailer/railtie"
# require "action_mailbox/engine"
# require "action_text/engine"
require "action_view/railtie"
require "action_cable/engine"
# require "rails/test_unit/railtie"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

module Dashboard
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.1

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w[assets tasks])

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    # config.time_zone = "Central Time (US & Canada)"
    # config.eager_load_paths << Rails.root.join("extras")

    # One worker for all Action Cable messages. Several handle them at the same time, and
    # then letters typed quickly reach a terminal in the wrong order. Nothing in
    # TerminalChannel may wait, because every terminal shares this worker.
    config.action_cable.worker_pool_size = 1

    # What has to outlive the classes in app/, which are replaced when code changes:
    # the running terminals (PtySessionStore) and the environment for their programs, which
    # takes seconds to find out (ShellEnvironment).
    config.x.terminals = Concurrent::Map.new
    config.x.shell_environment = nil

    # Don't generate system test files.
    config.generators.system_tests = nil
  end
end
