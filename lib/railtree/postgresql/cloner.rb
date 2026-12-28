require "digest"
require "securerandom"
require_relative "workflow"
require_relative "client"
require_relative "copy_guard"
require_relative "template_catalog"
require_relative "../upload_copier"

module Railtree
  module PostgreSQL
    # Copies main-checkout PostgreSQL development databases under the checkout lock.
    # Only a verified copy gets the final name, so db:prepare never sees a
    # half-restored database.
    class Cloner
      def run
        DatabaseUrls.require_isolation!
        roles = selected_roles
        @server = nil
        check_sources!(roles) if clone_config.fail_on_busy? || clone_config.snapshot?
        register_setup
        each_role(roles) { |client, role| copy(client, role) }
      end

      # Validate secondary sources first, then keep the prepared primary through
      # cleanup so prepare_primary_clone and upload validation run once on the
      # exact copy we publish.
      def reset(&cleanup)
        DatabaseUrls.require_isolation!
        roles = selected_roles
        @server = nil
        primary, others = roles.partition { |role| role.name == "primary" }
        check_sources!(others, reset: true) unless others.empty?

        run_cleanup = -> {
          cleanup.call
          register_setup
        }
        if primary.empty?
          run_cleanup.call
        else
          each_role(primary) { |client, role| copy(client, role, reset: true, &run_cleanup) }
        end
        each_role(others) { |client, role| copy(client, role) }
      end

      # Inspect, rebuild, or remove the sealed copies kept for busy sources.
      def snapshot(action)
        DatabaseUrls.require_isolation!
        raise Error, "Expected database.clone.on_busy: snapshot" unless Railtree.config.database.snapshot?
        unless %w[status refresh remove].include?(action)
          raise Error, "Usage: bin/worktree template status|refresh|remove"
        end

        @server = nil
        roles = selected_roles(require_clone_safety: false)
        with_snapshot_lock do
          case action
          when "refresh"
            refresh_snapshots(roles)
          when "remove"
            remove_snapshots(roles)
          when "status"
            each_role(roles) do |client, role|
              source = Railtree.config.database_name("development", role.name)
              name = snapshot_name(role)
              record = client.connect("postgres") { |connection| read_snapshot(client, connection, name, source) }
              puts record ? "Snapshot of #{source} from #{taken(record)}" : "No snapshot of #{source}"
            end
          end
        end
      end

      private
        def clone_config
          Railtree.config.database.clone
        end

        def register_setup
          @server = Cleaner.new(Railtree.identity, server: @server).register_setup if Railtree.config.database.prune?
        end

        def each_role(roles)
          roles.each do |role|
            client = Client.new(role.configuration_hash, server: @server)
            yield client, role
            @server ||= client.server
          end
        end

        def selected_roles(require_clone_safety: true)
          names = clone_config.roles
          options = Rails.application.config.railtree
          if require_clone_safety && names.include?("primary") && options.before_database_drop && !options.prepare_primary_clone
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
            source = Railtree.config.database_name("development", name)
            if configs.any? { |db| db.env_name != "development" && [ source, role.database ].include?(db.database) }
              raise Error, "Clone source or destination for #{name} is also configured outside development"
            end
            role
          end
          unless roles.map { |role| Client.local_endpoint(role.configuration_hash) }.uniq.one?
            raise Error, "Cloned databases must share a local PostgreSQL server"
          end
          roles
        end

        def copy(client, role, reset: false, &cleanup)
          source = Railtree.config.database_name("development", role.name)
          target = role.database
          source_oid = lookup_source(client, source, target, reset:)
          return if source_oid == :keep
          unless source_oid
            puts "#{source} is missing. Rails will prepare #{target} normally."
            cleanup&.call
            return
          end

          temporary = "railtree_clone_#{SecureRandom.hex(12)}"
          temporary_oid = nil
          uploads = UploadCopier.new(Railtree.current) if role.name == "primary" && clone_config.copy_primary_uploads?

          strategy = with_snapshot_lock do
            stage_copy(client, role, source, source_oid, temporary) { |oid| temporary_oid = oid }
          end
          prepare_staged(client, role, source, target, temporary, temporary_oid, uploads, &cleanup)
          publish_staged(client, role, source, source_oid, temporary, temporary_oid, target) { temporary_oid = nil }

          uploads&.report
          puts "Copied #{source} to #{target} using #{strategy || "pg_dump/pg_restore"}"
        ensure
          cleanup_staged(client, temporary, temporary_oid, uploads) if temporary_oid
        end

        def lookup_source(client, source, target, reset:)
          result = client.connect("postgres") do |connection|
            if !reset && client.database(connection, target)
              puts "Keeping existing #{target}"
              next :keep
            end
            client.database(connection, source)&.fetch("oid")
          end
          @server ||= client.server
          result
        end

        def stage_copy(client, role, source, source_oid, temporary)
          snapshot = snapshot_name(role) if clone_config.snapshot?
          strategy = nil
          client.verify_environment!(source, source_oid, "development") unless snapshot
          release_source_connections(source)
          client.connect("postgres") do |connection|
            if snapshot
              prepare_snapshot(client, connection, role, snapshot, source, source_oid)
              origin = snapshot
            elsif source_idle?(client, connection, source, source_oid)
              origin = source
            elsif clone_config.fail_on_busy?
              refuse_busy!(client, connection, source, source_oid)
            end

            # Defer Ctrl-C until we know which database this process created.
            Thread.handle_interrupt(Interrupt => :never) do
              strategy = client.template_copy(connection, origin, temporary) if origin
              if strategy || clone_config.dump_on_busy?
                client.create_restore_database(connection, source_oid, temporary) unless strategy
                yield client.database(connection, temporary).fetch("oid")
              end
            end
            if snapshot
              raise Error, "Snapshot #{snapshot} is busy" unless strategy
            else
              refuse_busy!(client, connection, source, source_oid) unless strategy || clone_config.dump_on_busy?
            end
            unless strategy
              clients = client.active_clients(connection, source_oid)
              details = clients.any? ? " (#{clients.join(", ")})" : ""
              puts "#{source} has active connections#{details}. Copying with pg_dump and pg_restore."
              client.dump_and_restore(connection, source, temporary)
            end
          end
          strategy
        end

        def prepare_staged(client, role, source, target, temporary, temporary_oid, uploads, &cleanup)
          client.verify_environment!(temporary, temporary_oid, "development") do |metadata, connection|
            verify_schema!(role, source, metadata, connection)
            CopyGuard.mark_copy!(
              metadata, connection,
              target:, oid: temporary_oid, source:,
              primary: role.name == "primary"
            )
            if cleanup
              uploads&.validate!(connection)
              cleanup.call
            end
            uploads&.copy!(connection)
          end
        end

        def publish_staged(client, role, source, source_oid, temporary, temporary_oid, target)
          client.connect("postgres") do |connection|
            client.verify_temporary!(connection, temporary, temporary_oid)
            raise Error, "Source changed for #{source}" unless client.database(connection, source)&.fetch("oid") == source_oid
            if role.name == "primary"
              Registry.new(Railtree.current, Railtree.config).protect_primary_clone(client.server)
            end
            Thread.handle_interrupt(Interrupt => :never) do
              client.rename_database(connection, temporary, target)
              yield # Disarm rollback before a pending interrupt can remove published uploads.
            end
          end
        end

        def cleanup_staged(client, temporary, temporary_oid, uploads)
          uploads&.rollback
          client.connect("postgres") do |connection|
            client.verify_temporary!(connection, temporary, temporary_oid)
            connection.drop_database(temporary)
          end
        end

        def check_sources!(roles, reset: false)
          with_snapshot_lock do
            each_role(roles) { |client, role| check_source!(client, role, reset:) }
          end
        end

        def check_source!(client, role, reset:)
          source = Railtree.config.database_name("development", role.name)
          oid, use_saved = client.connect("postgres") do |connection|
            next if !reset && client.database(connection, role.database)
            info = client.database(connection, source)
            next unless info
            oid = info.fetch("oid")
            busy = !info["sessions"].zero?
            if clone_config.fail_on_busy? && busy
              refuse_busy!(client, connection, source, oid)
            elsif clone_config.snapshot?
              record = read_snapshot(client, connection, snapshot_name(role), source)
              refuse_busy!(client, connection, source, oid, snapshot: true) if busy && !record
            end
            [ oid, clone_config.snapshot? && busy ]
          end
          verify_source!(client, role, source, oid, schema: !use_saved) if reset && oid
        end

        def source_idle?(client, connection, source, oid)
          state = client.wait_until_idle(connection, source, oid)
          raise Error, "Database changed for #{source}" if state == :changed
          state == :idle
        end

        def verify_source!(client, role, source, oid, schema: true)
          client.verify_environment!(source, oid, "development") do |metadata, connection|
            verify_schema!(role, source, metadata, connection) if schema
          end
        end

        def refuse_busy!(client, connection, source, source_oid, snapshot: false)
          clients = client.active_clients(connection, source_oid)
          by = clients.any? ? " by #{clients.join(", ")}" : ""
          if snapshot
            raise Error, "#{source} is in use#{by}. Close those sessions and retry to take a snapshot."
          end
          raise Error, "#{source} is in use#{by}. Close those sessions and retry, or set database.clone.on_busy: dump or snapshot in #{Config::FILE}."
        end

        def checkout
          Railtree.current || GitWorktree.new(Rails.root.to_s)
        end

        def snapshot_name(role)
          key = Digest::SHA256.hexdigest(File.join(checkout.common_dir, Railtree.config.name, role.name))[0, 24]
          "railtree_snapshot_#{key}"
        end

        def snapshot_catalog(client)
          TemplateCatalog.new(client, artifacts: false)
        end

        def read_snapshot(client, connection, name, source, slot: name)
          record = snapshot_catalog(client).read(connection, name, slot:)
          return nil unless record
          unless record[:files] == false && record[:digest] == Digest::SHA256.hexdigest(source)
            raise Error, "Refusing unverified snapshot #{name}"
          end
          record
        end

        # Initializers in the main checkout can leave idle sessions to the
        # source in the application's own pools. Leave open transactions and
        # connections held by other threads alone.
        def release_source_connections(source)
          ActiveRecord::Base.connection_handler.each_connection_pool do |pool|
            next unless pool.db_config.adapter == "postgresql" && pool.db_config.database.to_s == source
            pool.release_connection unless pool.active_connection?&.transaction_open?
            pool.flush!
          end
        end

        def prepare_snapshot(client, connection, role, name, source, oid)
          # Always check the live environment. For a saved snapshot, prepare_staged
          # checks the migration history on the copy we actually intend to publish.
          idle = source_idle?(client, connection, source, oid)
          verify_source!(client, role, source, oid, schema: idle)
          if idle
            record, = take_snapshot(client, connection, name, source, oid)
            return if record
          end

          record = read_snapshot(client, connection, name, source)
          refuse_busy!(client, connection, source, oid, snapshot: true) unless record
          puts "#{source} is in use. Copying its snapshot from #{taken(record)}."
        end

        def refresh_snapshots(roles)
          sources = []
          each_role(roles) do |client, role|
            source = Railtree.config.database_name("development", role.name)
            name = snapshot_name(role)
            release_source_connections(source)
            oid = client.connect("postgres") do |connection|
              read_snapshot(client, connection, name, source)
              info = client.database(connection, source)
              raise Error, "#{source} is missing" unless info
              source_oid = info.fetch("oid")
              unless source_idle?(client, connection, source, source_oid)
                refuse_busy!(client, connection, source, source_oid, snapshot: true)
              end
              source_oid
            end
            verify_source!(client, role, source, oid)
            sources << [ client, source, name, oid ]
          end

          sources.each do |client, source, name, oid|
            strategy = nil
            client.connect("postgres") do |connection|
              record, strategy = take_snapshot(client, connection, name, source, oid)
              refuse_busy!(client, connection, source, oid, snapshot: true) unless record
            end
            puts "Refreshed the snapshot of #{source} using #{strategy}"
          end
        end

        def remove_snapshots(roles)
          errors = []
          each_role(roles) do |client, role|
            source = Railtree.config.database_name("development", role.name)
            name = snapshot_name(role)
            client.connect("postgres") do |connection|
              record = read_snapshot(client, connection, name, source)
              connection.drop_database(name) if record
            end
          rescue Error => error
            errors << error.message
          end
          raise Error, errors.join("\n") unless errors.empty?
        end

        # Checkouts share a snapshot, so only one may replace or copy it at a time.
        def with_snapshot_lock(&block)
          return yield unless clone_config.snapshot?
          store = StateStore.new(checkout, Railtree.config)
          store.with_lock(store.template_lock_path, "Cannot lock template", &block)
        end

        def taken(record)
          Time.at(record.fetch(:created)).strftime("%Y-%m-%d %H:%M")
        end

        # Seals a copy of the idle source and swaps it atomically in place of
        # the previous snapshot. Returns nil if a session reached the source first.
        def take_snapshot(client, connection, name, source, source_oid)
          # Allow the source verification connection to finish disconnecting.
          return unless source_idle?(client, connection, source, source_oid)

          catalog = snapshot_catalog(client)
          previous = read_snapshot(client, connection, name, source)
          stage = "railtree_stage_#{SecureRandom.hex(12)}"
          stage_oid = nil
          strategy = nil
          Thread.handle_interrupt(Interrupt => :never) do
            strategy = client.template_copy(connection, source, stage)
            return unless strategy
            stage_oid = client.database(connection, stage).fetch("oid")
          end

          raise Error, "Source changed for #{source}" unless client.database(connection, source)&.fetch("oid") == source_oid
          raise Error, "Snapshot changed for #{source}" unless read_snapshot(client, connection, name, source) == previous

          backup = "railtree_previous_#{SecureRandom.hex(12)}" if previous
          Thread.handle_interrupt(Interrupt => :never) do
            connection.transaction do
              connection.execute("ALTER DATABASE #{connection.quote_table_name(stage)} ALLOW_CONNECTIONS false")
              catalog.write(connection, stage, slot: name, oid: stage_oid, used: 1, created: Time.now.to_i, digest: Digest::SHA256.hexdigest(source))
              client.rename_database(connection, name, backup) if previous
              client.rename_database(connection, stage, name)
            end
            stage_oid = nil
            if previous
              raise Error, "Snapshot changed: #{backup}" unless read_snapshot(client, connection, backup, source, slot: name) == previous
              connection.drop_database(backup)
            end
          end
          [ read_snapshot(client, connection, name, source), strategy ]
        ensure
          if stage_oid
            client.verify_temporary!(connection, stage, stage_oid)
            connection.drop_database(stage)
          end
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
end
