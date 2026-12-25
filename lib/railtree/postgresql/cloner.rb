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
        if clone_config.fail_on_busy?
          each_role(roles) { |client, role| check_source!(client, role) }
        end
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
        each_role(others) { |client, role| check_source!(client, role, reset: true) }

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
        @server = nil
        each_role(selected_roles) do |client, role|
          source = Railtree.config.database_name("development", role.name)
          name = snapshot_name(role)
          with_snapshot_lock do
            client.connect("postgres") do |connection|
              if action == "refresh"
                oid = client.database(connection, source)&.fetch("oid")
                raise Error, "#{source} is missing" unless oid
                unless client.wait_until_idle(connection, source, oid) == :idle && take_snapshot(client, connection, name, source)
                  refuse_busy!(client, connection, source, oid, snapshot: true)
                end
                puts "Refreshed the snapshot of #{source}"
              else
                record = snapshot_catalog(client).read(connection, name)
                connection.drop_database(name) if record && action == "remove"
                puts record ? "Snapshot of #{source} from #{taken(record)}" : "No snapshot of #{source}" if action == "status"
              end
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

        def selected_roles
          names = clone_config.roles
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

          client.verify_environment!(source, source_oid, "development")
          temporary = "railtree_clone_#{SecureRandom.hex(12)}"
          temporary_oid = nil
          uploads = UploadCopier.new(Railtree.current) if role.name == "primary" && clone_config.copy_primary_uploads?

          strategy = stage_copy(client, role, source, source_oid, temporary) { |oid| temporary_oid = oid }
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

        def stage_copy(client, role, source, source_oid, temporary, &block)
          snapshot = snapshot_name(role) if clone_config.snapshot_on_busy?
          with_snapshot_lock { copy_from(client, source, source_oid, temporary, snapshot:, &block) }
        end

        def copy_from(client, source, source_oid, temporary, snapshot: nil)
          strategy = nil
          client.connect("postgres") do |connection|
            state = client.wait_until_idle(connection, source, source_oid)
            raise Error, "Database changed for #{source}" if state == :changed
            refuse_busy!(client, connection, source, source_oid) if state == :busy && clone_config.fail_on_busy?
            origin = source
            if snapshot
              # Every checkout copies the snapshot, taken again whenever the
              # source is idle. A busy source offers the one it has.
              record = (take_snapshot(client, connection, snapshot, source) if state == :idle)
              unless record
                record = snapshot_catalog(client).read(connection, snapshot)
                refuse_busy!(client, connection, source, source_oid, snapshot: true) unless record
                puts "#{source} is in use. Copying its snapshot from #{taken(record)}."
              end
              origin = snapshot
              state = :idle
            end

            # Defer Ctrl-C until we know which database this process created.
            Thread.handle_interrupt(Interrupt => :never) do
              strategy = client.template_copy(connection, origin, temporary) if state == :idle
              if strategy || clone_config.dump_on_busy?
                client.create_restore_database(connection, source_oid, temporary) unless strategy
                yield client.database(connection, temporary).fetch("oid")
              end
            end
            refuse_busy!(client, connection, source, source_oid) unless strategy || clone_config.dump_on_busy?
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

        def check_source!(client, role, reset: false)
          source = Railtree.config.database_name("development", role.name)
          oid = client.connect("postgres") do |connection|
            next if !reset && client.database(connection, role.database)
            info = client.database(connection, source)
            next unless info
            if clone_config.fail_on_busy? && !info["sessions"].zero?
              refuse_busy!(client, connection, source, info.fetch("oid"))
            end
            info.fetch("oid")
          end
          return unless reset && oid

          client.verify_environment!(source, oid, "development") do |metadata, connection|
            verify_schema!(role, source, metadata, connection)
          end
        end

        def refuse_busy!(client, connection, source, source_oid, snapshot: false)
          clients = client.active_clients(connection, source_oid)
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

        def snapshot_catalog(client)
          TemplateCatalog.new(client, artifacts: false)
        end

        # Checkouts share a snapshot, so only one may replace or copy it at a time.
        def with_snapshot_lock(&block)
          return yield unless clone_config.snapshot_on_busy?
          store = StateStore.new(checkout, Railtree.config)
          store.with_lock(store.template_lock_path, "Cannot lock template", &block)
        end

        def taken(record)
          Time.at(record.fetch(:created)).strftime("%Y-%m-%d %H:%M")
        end

        # Seals a copy of the idle source and puts it in place of the last
        # snapshot. Returns nil if a session reached the source first.
        def take_snapshot(client, connection, name, source)
          catalog = snapshot_catalog(client)
          previous = catalog.read(connection, name)
          stage = "railtree_stage_#{SecureRandom.hex(12)}"
          Thread.handle_interrupt(Interrupt => :never) do
            return unless client.template_copy(connection, source, stage)
            begin
              oid = client.database(connection, stage).fetch("oid")
              connection.execute("ALTER DATABASE #{connection.quote_table_name(stage)} ALLOW_CONNECTIONS false")
              catalog.write(connection, stage, slot: name, oid:, used: 1, created: Time.now.to_i, digest: Digest::SHA256.hexdigest(source))
              connection.drop_database(name) if previous
              client.rename_database(connection, stage, name)
              stage = nil
            ensure
              connection.drop_database(stage) if stage
            end
          end
          catalog.read(connection, name)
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
