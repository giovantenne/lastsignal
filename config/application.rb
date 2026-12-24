require_relative "boot"

require "rails"
# Pick the frameworks you want:
require "active_model/railtie"
require "active_job/railtie"
require "active_record/railtie"
require "active_storage/engine"
require "action_controller/railtie"
require "action_mailer/railtie"
# require "action_mailbox/engine"
# require "action_text/engine"
require "action_view/railtie"
# require "action_cable/engine"
# require "rails/test_unit/railtie"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

module LastsignalApp
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.0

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

    # Don't generate system test files.
    config.generators.system_tests = nil

    # Use Solid Queue for Active Job
    config.active_job.queue_adapter = :solid_queue

    config.solid_queue.connects_to = { database: { writing: :queue } }

    # Mail jobs carry raw tokens in their arguments. Delete each job row as
    # soon as it has run instead of keeping it until the cleanup task.
    config.solid_queue.preserve_finished_jobs = false

    # Default queue name
    config.active_job.queue_name_prefix = "lastsignal"

    # Recipients and trusted contacts read their pages and emails in the
    # language the owner chose for them (Recipient#locale,
    # TrustedContact#locale); everything else is in English. A text missing
    # in another language is shown in English.
    config.i18n.available_locales = [ :en, :it, :de, :es, :fr ]
    config.i18n.default_locale = :en
    config.i18n.fallbacks = [ :en ]
  end
end
