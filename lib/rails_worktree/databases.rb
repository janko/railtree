require_relative "setup"
require_relative "registry"

module RailsWorktree
  # Runs only in a dedicated development Rails process. Switching the primary
  # pool also directs application models used by before_database_drop.
  class Databases
    def self.run(action)
      raise Error, "Worktree cleanup requires development" unless Rails.env.development?
      registry = Registry.new(GitWorktree.new(Rails.root), RailsWorktree.config)
      registry.run(action) do |identity, verify|
        new(identity).drop!(&verify)
      end
    rescue Error => error
      abort error.message
    end

    def initialize(identity, config = RailsWorktree.config)
      raise Error, "Invalid worktree identity" unless /\A[a-z0-9_]{1,12}_[0-9a-f]{8}\z/.match?(identity)

      @primary = config.database("development", identity:)
      @development = [ @primary ] + config.databases.map { |role| config.database("development", role, identity:) }
      @test = config.database("test", identity:)
      unless (@development + [ @test ]).all? { |name| name.match?(/\A[a-z0-9_]+\z/) && name.bytesize <= 63 }
        raise Error, "Invalid or overlong PostgreSQL database name"
      end
      @workers = /\A#{Regexp.escape(@test)}_[0-9]+\z/
    end

    def environment_for(name)
      return "development" if @development.include?(name)
      "test" if name == @test || name.match?(@workers)
    end

    def drop!
      raise Error, "Worktree cleanup requires development" unless Rails.env.development?
      original = ActiveRecord::Base.connection_db_config
      @config = original.configuration_hash
      verify_configuration!

      begin
        remaining = inventory
        yield
        return if remaining.empty?
        remaining.each { |name, oid| verify_environment!(name, oid) }
        callback = Rails.application.config.rails_worktree.before_database_drop
        if callback && remaining.key?(@primary)
          yield
          verify_environment!(@primary, remaining.fetch(@primary)) { callback.call }
        elsif callback
          warn "Skipping before_database_drop: #{@primary} is already absent"
        end

        # Drop the primary first. If interrupted after that, a retry can finish
        # the remaining databases without invoking the application again.
        remaining.keys.sort_by { |name| name == @primary ? 0 : 1 }.each do |name|
          verify_environment!(name, remaining.fetch(name))
          connect("postgres") do |connection|
            yield
            raise Error, "Database inventory changed for #{@primary}" unless remaining == targets(connection)
            connection.drop_database(name)
            puts "Dropped #{name}"
          end
          remaining.delete(name)
        end
        raise Error, "Databases reappeared for #{@primary}" unless inventory.empty?
      ensure
        ActiveRecord::Base.establish_connection(original)
      end
    end

    private
      def verify_configuration!
        configs = ActiveRecord::Base.configurations.configs_for(include_hidden: true)
        local, others = configs.partition { |db| ISOLATED_ENVIRONMENTS.include?(db.env_name) }
        unless @config[:adapter] == "postgresql" && local.all? { |db| db.adapter == "postgresql" }
          raise Error, "Worktree cleanup supports PostgreSQL only"
        end
        if others.any? { |db| environment_for(db.database.to_s) }
          raise Error, "Database is also configured outside development and test"
        end

        endpoints = local.map do |db|
          settings = db.configuration_hash
          unless db.database == RailsWorktree.database(db.env_name, db.name)
            raise Error, "Unexpected #{db.env_name} database for #{db.name}"
          end
          host = (settings[:host] || ENV["PGHOST"]).to_s
          socket = host.start_with?("/") && !host.include?(",")
          unless (host.empty? || socket || %w[localhost 127.0.0.1 ::1].include?(host)) &&
              !settings[:hostaddr] && !settings[:service] && !ENV["PGHOSTADDR"] && !ENV["PGSERVICE"]
            raise Error, "Refusing remote or ambiguous PostgreSQL endpoint"
          end
          [ host, (settings[:port] || ENV["PGPORT"]).to_s ]
        end
        primary = local.find { |db| db.env_name == "development" && db.name == "primary" }
        unless endpoints.uniq.one? && @config == primary&.configuration_hash
          raise Error, "Worktree databases must share a local PostgreSQL server"
        end
      end

      def connect(name)
        pool = ActiveRecord::Base.establish_connection(@config.merge(database: name))
        pool.with_connection do |connection|
          address = connection.select_value("SELECT host(inet_server_addr())")
          unless connection.current_database == name && [ nil, "127.0.0.1", "::1" ].include?(address)
            raise Error, "Unexpected PostgreSQL connection for #{name}"
          end
          yield connection
        end
      end

      def inventory
        connect("postgres") { |connection| targets(connection) }
      end

      def targets(connection)
        names = (@development + [ @test ]).map { |name| connection.quote(name) }
        rows = connection.select_rows(<<~SQL)
          SELECT datname, oid, pg_get_userbyid(datdba) = current_user, pg_stat_get_db_numbackends(oid)
            FROM pg_database
           WHERE datname IN (#{names.join(", ")}) OR datname ~ #{connection.quote("^#{@test}_[0-9]+$")}
        SQL
        rows.to_h do |name, oid, owned, sessions|
          raise Error, "Unexpected database #{name}" unless environment_for(name)
          raise Error, "Another user owns #{name}" unless owned
          raise Error, "Active connections to #{name}" unless sessions.zero?
          [ name, oid ]
        end
      end

      def verify_environment!(name, oid)
        connect(name) do |connection|
          actual = connection.select_value("SELECT oid FROM pg_database WHERE datname = current_database()")
          raise Error, "Database changed for #{name}" unless actual == oid
          metadata = connection.pool.internal_metadata
          unless metadata.table_exists? && metadata[:environment] == environment_for(name)
            raise Error, "Missing or unexpected Rails environment metadata in #{name}"
          end
          yield if block_given?
        end
      end
  end
end
