require "rails/railtie"

module Railtree
  class Railtie < Rails::Railtie
    config.railtree = ActiveSupport::OrderedOptions.new
    config.railtree.portless = true
    config.railtree.session_store = true

    config.before_initialize do |app|
      options = app.config.railtree
      app.config.x.worktree = Railtree.current

      if Rails.env.development?
        if Railtree.current && options.session_store
          app.config.session_store :cookie_store, key: "_#{Railtree.config.name}_session_#{Railtree.identity}"
        end

        if options.portless
          url_options = Railtree.url_options
          app.config.action_mailer.default_url_options = url_options if app.config.respond_to?(:action_mailer)
          app.routes.default_url_options = url_options
          app.config.hosts << url_options.fetch(:host)
        end
      end
    end

    initializer "railtree.database_guard", before: "active_record.initialize_database" do |app|
      if Railtree.current
        ActiveSupport.on_load(:active_record) do
          configurations = ActiveRecord::DatabaseConfigurations.new(app.config.database_configuration)
          configurations.configs_for(include_hidden: true).each do |database|
            next unless ISOLATED_ENVIRONMENTS.include?(database.env_name)

            expected = Railtree.database(database.env_name, database.name)
            unless database.database == expected
              raise ArgumentError, "Worktree database must be #{expected}. Remove database names from connection URLs, or unset the variables."
            end
          end
        end
      end
    end

    # Use the Rails processes already started by bin/setup and test preparation.
    rake_tasks do
      next unless ENV["RAILTREE_SETUP"]

      task = (Rake.application.top_level_tasks & %w[db:prepare db:reset]).first
      next unless task

      Rake::Task.define_task("db:load_config") do
        if Railtree.current && Railtree.config.prune? && ENV["RAILTREE_SETUP"] == Railtree.identity
          require_relative "databases"
          Databases.new(Railtree.identity).track_setup(Rake::Task[task])
        end
      end
    end

    generators do
      require_relative "../generators/railtree/install_generator"
    end
  end
end
