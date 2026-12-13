require "test_helper"
require "rails_worktree/setup"
require "rails_worktree/registry"
require_relative "support/postgresql"

class PostgreSQLTest < Minitest::Test
  include RepositoryFixture
  include PostgreSQL

  def test_prunes_only_the_registered_set_and_runs_the_callback_on_its_primary
    @registry.run("prune")
    selected = %w[development development_queue development_cable test test_0 test_15].map do |suffix|
      name = database(suffix)
      create(name, suffix.start_with?("test") ? "test" : "development", token: "orphan")
      name
    end
    keep = [ database("development", nil), database("test", nil), database("production", nil),
      database("production"), database("test_backup"), database("test_0_copy"), database("development_other"),
      "other_#{database("development")}" ]
    keep.each { |name| create(name, token: "keep") }
    remove_linked
    run_ok(@main, "prune", env: { "CALLBACK" => "yes" })
    assert_equal "orphan\n", File.read(@events)
    assert_empty names & selected
    assert_empty keep - names
    assert_empty @registry.run("prune")
  end

  def test_reused_path_reproduces_duplicate_table_and_prepares_uuid_schema
    migration("20240101000001", "bigint")
    run_ok(@linked, "--skip-server")
    primary = database("development")
    assert_equal "bigint", key_type(primary)
    remove_linked
    git(@main, "worktree", "add", "--quiet", "--detach", @linked)
    write_app(@linked)
    migration("20250101000001", "uuid")

    output, status = run_app(@linked, "db:prepare", script: "bin/rails")
    refute status.success?
    assert_includes output, "PG::DuplicateTable"
    assert_equal "bigint", key_type(primary)

    run_ok(@linked, "--skip-server")
    assert_equal "uuid", key_type(primary)
    connection(primary) { |db| db.exec("INSERT INTO widgets DEFAULT VALUES") }
    git(@linked, "switch", "--quiet", "-c", "another-branch")
    run_ok(@linked, "--skip-server")
    connection(primary) { |db| assert_equal "1", db.exec("SELECT count(*) FROM widgets").getvalue(0, 0) }
  end

  def test_archive_checks_the_entire_set_before_running_a_callback_or_dropping_anything
    primary = database("development")
    worker = database("test_15")
    create(primary, token: "archive")
    create(worker, nil)
    @registry.run("prune")
    env = { "CALLBACK" => "yes" }
    connection(worker) do
      assert_failure(/Active connections/, @linked, "archive", env:)
    end
    assert_failure(/metadata/, @linked, "archive", env:)
    connection(worker) do |db|
      db.exec("CREATE TABLE ar_internal_metadata (key text PRIMARY KEY, value text)")
      db.exec("INSERT INTO ar_internal_metadata VALUES ('environment', 'production')")
    end
    assert_failure(/metadata/, @linked, "archive", env:)
    connection(worker) { |db| db.exec("UPDATE ar_internal_metadata SET value='test'") }
    @admin.exec("CREATE ROLE #{@app}")
    @admin.exec("ALTER DATABASE #{worker} OWNER TO #{@app}")
    assert_failure(/Another user owns/, @linked, "archive", env:)
    refute File.exist?(@events)
    assert_includes names, primary
    assert_includes names, worker

    @admin.exec("ALTER DATABASE #{worker} OWNER TO rw_test")
    FileUtils.touch(@tree.git_path(RailsWorktree::Setup::MARKER))
    run_ok(@linked, "archive", env:)
    assert_equal "archive\n", File.read(@events)
    assert_empty names & [ primary, worker ]
    refute File.exist?(@tree.git_path(RailsWorktree::Setup::MARKER))
    remove_linked
    assert_empty @registry.run("prune")
  end

  def test_callback_failure_preserves_the_registration_and_blocks_replacement_before_setup
    primary = database("development")
    create(primary, token: "original")
    create(database("test"), "test")
    @registry.run("prune")
    remove_linked
    git(@main, "worktree", "add", "--detach", @linked)
    write_app(@linked)
    assert_failure(/callback failed/, @linked, "--skip-server", env: { "CALLBACK" => "fail" })
    assert_equal "original\n", File.read(@events)
    assert_includes names, primary
    assert_includes names, database("test")
    run_ok(@linked, "--skip-server", env: { "CALLBACK" => "yes" })
    assert_equal "original\noriginal\nsetup\n", File.read(@events)
  end

  def test_unrelated_failure_warns_and_setup_continues_then_prune_retries
    other = "#{@linked}-other"
    git(@main, "worktree", "add", "--detach", other)
    primary = database("development", RailsWorktree::GitWorktree.new(other))
    create(primary, token: "other")
    @registry.run("prune")
    git(@main, "worktree", "remove", other)
    output = run_ok(@linked, "--skip-server", env: { "CALLBACK" => "fail" })
    assert_includes output, "callback failed"
    assert_equal "other\nsetup\n", File.read(@events)
    assert_equal [ other ], @registry.run("prune")
    run_ok(@linked, "prune", env: { "CALLBACK" => "yes" })
    refute_includes names, primary
    assert_includes names, database("development")
  end

  def test_interrupted_cleanup_recovers_without_primary_and_without_another_callback
    @registry.run("prune")
    create(database("development_queue"))
    create(database("test_0"), "test")
    remove_linked
    output = run_ok(@main, "prune", env: { "CALLBACK" => "yes" })
    assert_includes output, "already absent"
    refute File.exist?(@events)
    assert_empty names & [ database("development_queue"), database("test_0") ]
    assert_empty @registry.run("prune")
  end

  def test_no_database_is_different_from_an_unavailable_server_or_an_unsafe_endpoint
    @registry.run("prune")
    remove_linked
    yaml = File.join(@main, "config/database.yml")
    original = File.read(yaml)
    File.write(yaml, original.sub(@socket, "#{@socket}/absent"))
    assert_failure(/failed/, @main, "prune")
    assert_equal [ @linked ], @registry.run("prune")
    File.write(yaml, original.sub(@socket, "remote.invalid"))
    assert_failure(/remote or ambiguous/, @main, "prune")
    assert_equal [ @linked ], @registry.run("prune")
    File.write(yaml, original)
    run_ok(@main, "prune")
    assert_empty @registry.run("prune")
  end

  def test_an_independent_clone_sharing_the_server_keeps_its_live_databases
    clone = File.join(@directory, "clone")
    linked = File.join(@directory, "clone-worktree")
    git(@main, "clone", "--quiet", @main, clone)
    git(clone, "worktree", "add", "--detach", linked)
    other = RailsWorktree::GitWorktree.new(linked)
    RailsWorktree::Registry.new(other, config).run("prepare")
    foreign = database("development", other)
    create(foreign)
    create(database("development"))
    @registry.run("prune")
    remove_linked
    run_ok(@main, "prune")
    assert_includes names, foreign
    refute_includes names, database("development")
  end

  def test_refuses_a_production_alias_even_when_rails_metadata_says_development
    primary = database("development")
    create(primary)
    @registry.run("prune")
    remove_linked
    yaml = File.join(@main, "config/database.yml")
    File.write(yaml, File.read(yaml).sub("#{@app}_production", primary))
    assert_failure(/outside development and test/, @main, "prune")
    assert_includes names, primary
    assert_equal [ @linked ], @registry.run("prune")
  end

  def test_callback_restores_original_connection_and_changed_inventory_prevents_drops
    primary = database("development")
    create(primary, token: "orphan")
    create(database("development", nil), token: "main")
    @registry.run("prune")
    remove_linked
    script = <<~'APP'
      require "rails_worktree/databases"
      initial = ActiveRecord::Base.connection_db_config
      Rails.application.config.rails_worktree.before_database_drop = -> {
        raise "wrong target" unless Resource.pluck(:token) == ["orphan"]
        Resource.connection_pool.with_connection do |connection|
          connection.execute("CREATE DATABASE #{connection.current_database.sub(/_development$/, '_test')}")
        end
      }
      begin
        RailsWorktree::Databases.run("prune")
      rescue SystemExit => error
        raise if error.success?
      end
      raise "not restored" unless initial == ActiveRecord::Base.connection_db_config && Resource.pluck(:token) == ["main"]
    APP
    output = run_ok(@main, "runner", script, script: "bin/rails")
    assert_includes output, "inventory changed"
    assert_includes names, primary
    assert_equal [ @linked ], @registry.run("prune")
  end

  private
    def assert_failure(pattern, ...)
      output, status = run_app(...)
      refute status.success?, output
      assert_match pattern, output
    end

    def migration(version, type)
      File.write(File.join(@linked, "db/migrate/#{version}_create_widgets.rb"), <<~RUBY)
        class CreateWidgets < ActiveRecord::Migration[8.0]
          def change
            create_table :widgets, id: :#{type}
          end
        end
      RUBY
    end

    def key_type(name)
      connection(name) do |db|
        db.exec("SELECT data_type FROM information_schema.columns WHERE table_name='widgets' AND column_name='id'").getvalue(0, 0)
      end
    end
end
