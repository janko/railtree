require "digest"
require "securerandom"
require_relative "databases"
require_relative "adapters/postgresql"

module Railtree
  # Copies main-checkout PostgreSQL development databases under the checkout lock.
  # Only a verified copy gets the final name, so db:prepare never sees a
  # half-restored database.
  class DatabaseCloner
    def run(validate_only: false)
      DatabaseUrls.require_isolation!
      roles = selected_roles
      @server = nil
      if !validate_only && Railtree.config.clone_on_busy == "fail"
        roles.each do |role|
          adapter = build_adapter(role.configuration_hash)
          check_idle_source!(adapter, role)
          @server ||= adapter.server
        end
      end
      @server = Databases.new(Railtree.identity).register_setup if Railtree.config.prune? && !validate_only
      roles.each do |role|
        adapter = build_adapter(role.configuration_hash)
        with_snapshot_lock { copy(adapter, role, validate_only:) }
        @server ||= adapter.server
      end
    end

    # Inspect, rebuild, or remove the sealed copies kept for busy sources.
    def snapshots(action)
      DatabaseUrls.require_isolation!
      @server = nil
      selected_roles.each do |role|
        adapter = build_adapter(role.configuration_hash)
        source = Railtree.config.database("development", role.name)
        name = snapshot_name(role)
        if action == "refresh"
          oid = adapter.connect("postgres") { |connection| adapter.database(connection, source)&.fetch("oid") }
          raise Error, "#{source} is missing" unless oid
          adapter.verify_environment!(source, oid, "development")
        end
        with_snapshot_lock do
          adapter.connect("postgres") do |connection|
            record = read_snapshot(adapter, connection, name, source)
            case action
            when "status"
              puts record ? "Snapshot of #{source} from #{taken(record)}" : "No snapshot of #{source}"
            when "remove"
              connection.drop_database(name) if record
            when "refresh"
              state = adapter.wait_until_idle(connection, source, oid)
              raise Error, "Database changed for #{source}" if state == :changed
              unless state == :idle && take_snapshot(adapter, connection, name, source, record)
                refuse_busy!(adapter, connection, source, oid, snapshot: true)
              end
              puts "Refreshed the snapshot of #{source}"
            end
          end
        end
        @server ||= adapter.server
      end
    end

    private
      def build_adapter(config_hash)
        Adapters::PostgreSQL.new(config_hash, server: @server)
      end

      def selected_roles
        names = Railtree.config.clone_roles
        options = Rails.application.config.railtree
        if names.include?("primary") && options.before_database_drop && !options.prepare_primary_clone
          raise Error, "Cannot clone primary with before_database_drop without prepare_primary_clone. Copied records can reference the main checkout's resources."
        end

        configs = ActiveRecord::Base.configurations.configs_for(include_hidden: true)
        roles = names.uniq.map do |name|
          role = configs.find { |db| db.env_name == "development" && db.name == name }
          unless role && role.adapter == "postgresql" && role.database_tasks? && !role.replica?
            raise Error, "Cannot clone #{name}. Select a managed PostgreSQL development writer."
          end
          unless role.database == Railtree.database("development", name)
            raise Error, "Cloning requires conventional Railtree names for development.#{name}"
          end
          source = Railtree.config.database("development", name)
          if configs.any? { |db| db.env_name != "development" && [ source, role.database ].include?(db.database) }
            raise Error, "Clone source or destination for #{name} is also configured outside development"
          end
          role
        end
        unless roles.map { |role| Adapters::PostgreSQL.local_endpoint(role.configuration_hash) }.uniq.one?
          raise Error, "Cloned databases must share a local PostgreSQL server"
        end
        roles
      end

      def copy(adapter, role, validate_only:)
        source = Railtree.config.database("development", role.name)
        target = role.database
        source_oid = adapter.connect("postgres") do |connection|
          if !validate_only && adapter.database(connection, target)
            puts "Keeping existing #{target}"
            return
          end
          info = adapter.database(connection, source)
          if info && validate_only && Railtree.config.clone_on_busy == "fail" && !info["sessions"].zero?
            refuse_busy!(adapter, connection, source, info.fetch("oid"))
          end
          info&.fetch("oid")
        end
        unless source_oid
          puts "#{source} is missing. Rails will prepare #{target} normally."
          return
        end
        adapter.verify_environment!(source, source_oid, "development") do |metadata, connection|
          verify_schema!(role, source, metadata, connection) if validate_only
        end
        return if validate_only

        strategy = temporary_oid = snapshot = nil
        temporary = "railtree_clone_#{SecureRandom.hex(12)}"
        adapter.connect("postgres") do |connection|
          state = adapter.wait_until_idle(connection, source, source_oid)
          raise Error, "Database changed for #{source}" if state == :changed
          refuse_busy!(adapter, connection, source, source_oid) if state == :busy && Railtree.config.clone_on_busy == "fail"
          origin = source
          if Railtree.config.snapshot?
            # Every checkout copies the snapshot, taken again whenever the
            # source is idle. A busy source offers the one it has.
            origin = snapshot_name(role)
            snapshot = read_snapshot(adapter, connection, origin, source)
            if state == :idle && take_snapshot(adapter, connection, origin, source, snapshot)
              snapshot = read_snapshot(adapter, connection, origin, source)
            end
            refuse_busy!(adapter, connection, source, source_oid, snapshot: true) unless snapshot
            state = :idle
          end

          # Defer Ctrl-C until we know which database this process created.
          Thread.handle_interrupt(Interrupt => :never) do
            strategy = adapter.template_copy(connection, origin, temporary) if state == :idle
            if strategy || Railtree.config.clone_on_busy == "dump"
              adapter.create_restore_database(connection, source_oid, temporary) unless strategy
              temporary_oid = adapter.database(connection, temporary).fetch("oid")
            end
          end
          refuse_busy!(adapter, connection, source, source_oid) unless strategy || Railtree.config.clone_on_busy == "dump"
          unless strategy
            clients = adapter.active_clients(connection, source_oid)
            details = clients.any? ? " (#{clients.join(", ")})" : ""
            puts "#{source} has active connections#{details}. Copying with pg_dump and pg_restore."
            adapter.dump_and_restore(connection, source, temporary)
          end
        end

        adapter.verify_environment!(temporary, temporary_oid, "development") do |metadata, connection|
          verify_schema!(role, source, metadata, connection)
          adapter.mark_copy(metadata, connection, target, temporary_oid, source, primary: role.name == "primary")
        end
        adapter.connect("postgres") do |connection|
          adapter.verify_temporary!(connection, temporary, temporary_oid)
          raise Error, "Source changed for #{source}" unless adapter.database(connection, source)&.fetch("oid") == source_oid
          if role.name == "primary"
            Registry.new(Railtree.current, Railtree.config).protect_primary_clone(adapter.server)
          end
          adapter.rename_database(connection, temporary, target)
          temporary_oid = nil
        end
        from = " (snapshot from #{taken(snapshot)})" if snapshot
        puts "Copied #{source}#{from} to #{target} using #{strategy || "pg_dump/pg_restore"}"
      ensure
        if temporary_oid
          adapter.connect("postgres") do |connection|
            adapter.verify_temporary!(connection, temporary, temporary_oid)
            connection.drop_database(temporary)
          end
        end
      end

      def check_idle_source!(adapter, role)
        source = Railtree.config.database("development", role.name)
        adapter.connect("postgres") do |connection|
          next if adapter.database(connection, role.database)
          info = adapter.database(connection, source)
          refuse_busy!(adapter, connection, source, info.fetch("oid")) if info && !info["sessions"].zero?
        end
      end

      def refuse_busy!(adapter, connection, source, source_oid, snapshot: false)
        clients = adapter.active_clients(connection, source_oid)
        by = clients.any? ? " by #{clients.join(", ")}" : ""
        advice = snapshot ? "to take a snapshot" : "or set database.clone.on_busy: dump in #{Config::FILE}"
        raise Error, "#{source} is in use#{by}. Close those sessions and retry, #{advice}."
      end

      def checkout
        Railtree.current || GitWorktree.new(Rails.root.to_s)
      end

      def snapshot_name(role)
        key = Digest::SHA256.hexdigest(File.join(checkout.common_dir, Railtree.config.name, role.name))[0, 24]
        "railtree_snapshot_#{key}"
      end

      # Checkouts share a snapshot, so only one may replace or copy it at a time.
      def with_snapshot_lock(&block)
        return yield unless Railtree.config.snapshot?
        store = StateStore.new(checkout, Railtree.config)
        store.with_lock(store.template_lock_path, "Cannot lock template", &block)
      end

      def read_snapshot(adapter, connection, name, source)
        record = adapter.read_template_metadata(connection, name)
        raise Error, "Unexpected snapshot #{name}" if record && record[:digest] != Digest::SHA256.hexdigest(source)
        record
      end

      def taken(record)
        Time.at(record.fetch(:created)).strftime("%Y-%m-%d %H:%M")
      end

      # Seals a copy of the idle source under the snapshot's name and drops the
      # one it replaces. Returns false if a session reached the source first.
      def take_snapshot(adapter, connection, name, source, previous)
        stage = "railtree_stage_#{SecureRandom.hex(12)}"
        backup = "railtree_previous_#{SecureRandom.hex(12)}"
        Thread.handle_interrupt(Interrupt => :never) do
          return false unless adapter.template_copy(connection, source, stage)
          begin
            oid = adapter.database(connection, stage).fetch("oid")
            connection.transaction do
              connection.execute("ALTER DATABASE #{connection.quote_table_name(stage)} ALLOW_CONNECTIONS false")
              adapter.write_template_metadata(connection, stage, slot: name, oid:, used: 1, artifacts: false,
                created: Time.now.to_i, digest: Digest::SHA256.hexdigest(source))
              adapter.rename_database(connection, name, backup) if previous
              adapter.rename_database(connection, stage, name)
            end
            stage = nil
            connection.drop_database(backup) if previous
          ensure
            connection.drop_database(stage) if stage
          end
        end
        true
      end

      def verify_schema!(role, source, metadata, connection)
        raise Error, "Cloning requires Rails metadata" unless metadata.enabled?
        # Match db:prepare's initialization check before publishing the copy.
        return if connection.pool.schema_migration.table_exists?

        dump = ActiveRecord::Tasks::DatabaseTasks.schema_dump_path(role)
        if dump && File.exist?(dump)
          raise Error, "Cannot clone #{source} without a migration table. Rails would reload #{dump} over the copied data."
        end
      end
  end
end
