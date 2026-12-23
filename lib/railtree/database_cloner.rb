require "open3"
require "securerandom"
require_relative "databases"

module Railtree
  # Runs in its own Rails task under the checkout lock. Only a verified copy
  # gets the final name, so db:prepare never sees a half-restored database.
  class DatabaseCloner
    include PostgreSQLConnection

    def run
      original = ActiveRecord::Base.connection_db_config
      roles = selected_roles
      @server = Databases.new(Railtree.identity).register_setup if Railtree.config.prune?
      roles.each do |role|
        @config = role.configuration_hash
        copy(role)
      end
    ensure
      ActiveRecord::Base.establish_connection(original) if original
    end

    private
      def selected_roles
        names = Railtree.config.clone_databases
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
          if configs.any? { |db| db.env_name != "development" && [source, role.database].include?(db.database) }
            raise Error, "Clone source or destination for #{name} is also configured outside development"
          end
          role
        end
        unless roles.map { |role| local_endpoint(role.configuration_hash) }.uniq.one?
          raise Error, "Cloned databases must share a local PostgreSQL server"
        end
        roles
      end

      def database(connection, name)
        row = connection.select_one(<<~SQL)
          SELECT oid, pg_get_userbyid(datdba) = current_user AS owned, pg_stat_get_db_numbackends(oid) AS sessions
          FROM pg_database WHERE datname = #{connection.quote(name)}
        SQL
        raise Error, "Another user owns #{name}" if row && !row["owned"]
        row
      end

      def copy(role)
        source = Railtree.config.database("development", role.name)
        target = role.database
        source_oid = connect("postgres") do |connection|
          if database(connection, target)
            puts "Keeping existing #{target}"
            return
          end
          database(connection, source)&.fetch("oid")
        end
        unless source_oid
          puts "#{source} is missing. Rails will prepare #{target} normally."
          return
        end
        verify_environment!(source, source_oid, "development")

        strategy = temporary_oid = nil
        temporary = "railtree_clone_#{SecureRandom.hex(12)}"
        connect("postgres") do |connection|
          info = database(connection, source)
          raise Error, "Database changed for #{source}" unless info && info["oid"] == source_oid

          # Defer Ctrl-C until we know which database this process created.
          Thread.handle_interrupt(Interrupt => :never) do
            strategy = template_copy(connection, source, temporary) if info["sessions"].zero?
            create_restore_database(connection, source_oid, temporary) unless strategy
            temporary_oid = database(connection, temporary).fetch("oid")
          end
          unless strategy
            puts "#{source} has active connections. Copying with pg_dump and pg_restore."
            dump_and_restore(connection, source, temporary)
          end
        end

        verify_environment!(temporary, temporary_oid, "development") do |metadata, connection|
          raise Error, "Cloning requires Rails metadata" unless metadata.enabled?
          # Match db:prepare's initialization check before publishing the copy.
          unless ActiveRecord::Base.connection_pool.schema_migration.table_exists?
            dump = ActiveRecord::Tasks::DatabaseTasks.schema_dump_path(role)
            if dump && File.exist?(dump)
              raise Error, "Cannot clone #{source} without a migration table. Rails would reload #{dump} over the copied data."
            end
          end
          prepare = Rails.application.config.railtree.prepare_primary_clone
          if role.name == "primary" && prepare
            stamp = preparation_stamp(connection, target, temporary_oid)
            raise Error, "prepare_primary_clone failed" if prepare.call(connection) == false
            metadata[:railtree_prepared_primary] = stamp
          end
          metadata[:railtree_cloned_from] = source
        end
        connect("postgres") do |connection|
          verify_temporary!(connection, temporary, temporary_oid)
          raise Error, "Source changed for #{source}" unless database(connection, source)&.fetch("oid") == source_oid
          if role.name == "primary"
            Registry.new(Railtree.current, Railtree.config).protect_primary_clone(@server)
          end
          connection.execute(<<~SQL)
            ALTER DATABASE #{connection.quote_table_name(temporary)} RENAME TO #{connection.quote_table_name(target)}
          SQL
          temporary_oid = nil
        end
        puts "Copied #{source} to #{target} using #{strategy || 'pg_dump/pg_restore'}"
      ensure
        if temporary_oid
          connect("postgres") do |connection|
            verify_temporary!(connection, temporary, temporary_oid)
            connection.drop_database(temporary)
          end
        end
      end

      def verify_temporary!(connection, name, oid)
        # The backend that verified the copy can still be disconnecting.
        # Wait only for the same owned database. Never terminate sessions.
        0.upto(20) do |attempt|
          info = database(connection, name)
          break unless info && info["oid"] == oid
          return if info["sessions"].zero?
          sleep 0.025 if attempt < 20
        end
        raise Error, "Cannot verify temporary database #{name}. Review it manually."
      end

      def template_copy(connection, source, temporary)
        # Omit ENCODING so PostgreSQL inherits the source's encoding.
        sql = "CREATE DATABASE #{connection.quote_table_name(temporary)} TEMPLATE #{connection.quote_table_name(source)}"
        # ENOTSUP shares its SQLSTATE with unrelated failures. Only rely on
        # the message text when the server uses untranslated diagnostics.
        if !connection.select_value("SELECT 1 FROM pg_settings WHERE name = 'file_copy_method' AND 'clone' = ANY(enumvals)")
          reason = "clone unavailable"
        elsif !%w[C POSIX].include?(connection.select_value("SHOW lc_messages"))
          reason = "localized diagnostics"
        else
          connection.execute("SET file_copy_method = clone")
          begin
            connection.execute("#{sql} STRATEGY = FILE_COPY")
            return "PostgreSQL FILE_COPY (clone)"
          rescue ActiveRecord::StatementInvalid => error
            raise unless unsupported_clone?(error.cause)
            connection.execute("SET file_copy_method = copy")
            reason = "filesystem cloning unsupported"
          end
        end
        connection.execute(sql)
        "ordinary template copy (#{reason})"
      rescue ActiveRecord::StatementInvalid => error
        # A session can connect between our inventory and CREATE DATABASE.
        raise unless error.cause.is_a?(PG::ObjectInUse)
        nil
      end

      # PostgreSQL reports ENOTSUP from clone_file as an internal error.
      # Never retry generic I/O, permission or disk space failures.
      def unsupported_clone?(cause)
        return false unless cause.is_a?(PG::InternalError) || cause.is_a?(PG::FeatureNotSupported)
        message = cause.result.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY)
        message.match?(/\Acould not clone file .*: (?:operation not supported|not supported|function not implemented|(?:invalid )?cross-device link)\z/i)
      end

      def create_restore_database(connection, source_oid, temporary)
        # Provider columns vary by server version. PostgreSQL 17 renamed
        # daticulocale to datlocale and added the builtin provider.
        settings = connection.select_one(<<~SQL)
          SELECT pg_encoding_to_char(encoding) AS encoding, datcollate, datctype,
                 to_jsonb(d)->>'datlocprovider' AS provider,
                 COALESCE(to_jsonb(d)->>'datlocale', to_jsonb(d)->>'daticulocale') AS locale,
                 to_jsonb(d)->>'daticurules' AS rules
          FROM pg_catalog.pg_database d WHERE oid = #{connection.quote(source_oid)}
        SQL
        raise Error, "Clone source disappeared" unless settings
        options = {
          "ENCODING" => settings["encoding"],
          "LC_COLLATE" => settings["datcollate"],
          "LC_CTYPE" => settings["datctype"]
        }
        case settings["provider"]
        when "i"
          options["LOCALE_PROVIDER"] = "icu"
          options["ICU_LOCALE"] = settings.fetch("locale")
          options["ICU_RULES"] = settings["rules"] if settings["rules"]
        when "b"
          options["LOCALE_PROVIDER"] = "builtin"
          options["BUILTIN_LOCALE"] = settings.fetch("locale")
        when "c"
          options["LOCALE_PROVIDER"] = "libc"
        when nil # Servers before PostgreSQL 15 only support libc.
        else
          raise Error, "Unsupported PostgreSQL locale provider"
        end
        clauses = options.map { |key, value| "#{key} = #{connection.quote(value)}" }
        connection.execute("CREATE DATABASE #{connection.quote_table_name(temporary)} TEMPLATE template0 #{clauses.join(' ')}")
      end

      def dump_and_restore(connection, source, temporary)
        pg = connection.raw_connection
        # Let libpq supply the environment variable names for this version.
        # Keep the verified endpoint and the explicit database arguments.
        env = pg.conninfo.each_with_object({}) do |option, values|
          key = option[:envvar]
          next unless key && option[:val]
          next if %w[PGDATABASE PGSERVICE PGHOSTADDR].include?(key)
          values[key] = option[:val]
        end
        env.merge!("PGHOST" => pg.host, "PGPORT" => pg.port.to_s, "PGUSER" => pg.user, "PGPASSWORD" => pg.pass)
        # Wait for the restore connection to close before removing an interrupted copy.
        statuses = Thread.handle_interrupt(Interrupt => :never) do
          Open3.pipeline(
            [env, "pg_dump", "--no-password", "--format=custom", "--compress=0", source],
            [env, "pg_restore", "--no-password", "--no-owner", "--no-acl", "--exit-on-error", "--dbname", temporary]
          )
        end
        raise Error, "pg_dump or pg_restore failed while copying #{source}" unless statuses.all?(&:success?)
      rescue Errno::ENOENT
        raise Error, "Install PostgreSQL client tools (pg_dump and pg_restore) or disconnect sessions from #{source} and retry"
      end
  end
end
