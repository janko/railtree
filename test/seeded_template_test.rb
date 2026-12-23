require "test_helper"
require "railtree/registry"
require "railtree/setup"
require "timeout"
require_relative "support/postgresql"

class SeededTemplateTest < Minitest::Test
  include RepositoryFixture
  include PostgreSQL

  def setup
    super
    configure(@linked)
    @target = database("development")
    @source = database("development", nil)
    @template = "railtree_template_#{Digest::SHA256.hexdigest(File.join(@tree.common_dir, @app))[0, 24]}"
  end

  def test_primary_is_seeded_once_and_never_copies_development_records
    create(@source, token: "source")
    out = run_ok(@linked, "--agent-hook")
    assert_includes out, "Built seeded template"
    assert_includes out, "Copied #{@template}"
    assert_equal ["seeded"], tokens(@target)
    assert_equal ["source"], tokens(@source)
    refute table?(database("development_queue"), "resources")
    refute table?(database("development_cable"), "resources")
    assert_equal [], tokens(database("test"))
    assert_equal "f", @admin.exec_params("SELECT datallowconn FROM pg_database WHERE datname = $1", [@template]).getvalue(0, 0)
    connection(@target) { |db| db.exec("UPDATE resources SET token = 'edited'") }
    assert_empty run_ok(@linked, "--agent-hook")
    refute_includes run_ok(@linked, "--skip-server"), "Copied "
    assert_equal ["edited"], tokens(@target)
    run_ok(@linked, "archive")
    assert_includes names, @template
    assert_includes run_ok(@linked, "--skip-server"), "Copied #{@template}"
    assert_equal ["seeded"], tokens(@target)
  end

  def test_concurrent_worktrees_share_a_single_clean_build
    other = File.join(@directory, "another")
    git(@main, "worktree", "add", "--quiet", "--detach", other)
    write_app(other)
    configure(other)
    results = [@linked, other].map { |root| Thread.new { run_app(root, "--skip-server") } }.map(&:value)
    results.each do |output, status|
      assert status.success?, output
      assert_includes output, "Copied #{@template}"
    end
    assert_equal 1, results.count { |out, _| out.include?("Built seeded template") }
    assert_equal ["seeded"], tokens(@target)
    assert_equal ["seeded"], tokens(database("development", Railtree::GitWorktree.new(other)))
  end

  def test_fresh_agent_waits_for_a_one_time_seeded_build_without_pruning
    File.write(File.join(@linked, "config/worktree.yml"), "name: #{@app}\n")
    ready = File.join(@directory, "building")
    release = File.join(@directory, "continue")
    File.open(File.join(@linked, "db/seeds.rb"), "a") do |file|
      file.puts <<~RUBY
        if ENV["PAUSE_BUILD"] && Rails.env.development?
          require "timeout"
          File.write(#{ready.inspect}, "")
          Timeout.timeout(30) { sleep 0.02 until File.exist?(#{release.inspect}) }
        end
      RUBY
    end
    # Signal just before the fresh process tries to enter setup. It must
    # find the same lock held, even though its default strategy is fresh.
    waiting = File.join(@directory, "waiting")
    wrapper = File.join(@linked, "bin/worktree")
    File.write(wrapper, <<~RUBY + File.read(wrapper))
      if ARGV.include?("--agent-hook")
        File.prepend(Module.new do
          def flock(mode)
            File.write(#{waiting.inspect}, "") if path.end_with?("-setup.lock")
            super
          end
        end)
      end
    RUBY
    build = Thread.new { run_app(@linked, "--database-strategy=seeded", "--skip-server", env: { "PAUSE_BUILD" => "1" }) }
    Timeout.timeout(20) { sleep 0.02 until File.exist?(ready) || !build.alive? }
    assert File.exist?(ready)
    agent = Thread.new { run_app(@linked, "--agent-hook") }
    Timeout.timeout(20) { sleep 0.02 until File.exist?(waiting) || !agent.alive? }
    assert File.exist?(waiting)
    refute File.exist?(@events)
    File.write(release, "")
    [build, agent].each do |thread|
      output, status = thread.value
      assert status.success?, output
    end
    assert_equal "setup\n", File.read(@events)
    assert_equal ["seeded"], tokens(@target)
  ensure
    File.write(release, "") if release
    build&.join
    agent&.join
  end

  def test_schema_changes_and_new_migrations_refresh_the_template
    run_ok(@linked, "--skip-server")
    run_ok(@linked, "archive")
    File.open(File.join(@linked, "db/schema.rb"), "a") do |f|
      f.puts "ActiveRecord::Schema[8.0].define { create_table :widgets }"
    end
    assert_includes run_ok(@linked, "--skip-server"), "Built seeded template"
    assert table?(@target, "widgets")
    run_ok(@linked, "archive")
    File.write(File.join(@linked, "db/migrate/20260101000000_create_parts.rb"), <<~RUBY)
      class CreateParts < ActiveRecord::Migration[8.0]
        def change
          create_table :parts
        end
      end
    RUBY
    assert_includes run_ok(@linked, "--skip-server"), "Built seeded template"
    assert table?(@target, "parts")
  end

  def test_interrupted_or_failed_schema_is_never_published
    file = File.join(@linked, "db/schema.rb")
    schema = File.read(file)
    before = names.sort
    ["raise Interrupt", "raise 'broken schema'"].each do |line|
      File.write(file, schema + line + "\n")
      output, status = run_app(@linked, "--skip-server")
      refute status.success?, output
      assert_equal before, names.sort
    end
    File.write(file, schema)
    run_ok(@linked, "--skip-server")
    assert_equal ["seeded"], tokens(@target)
  end

  def test_unrecognized_template_is_never_replaced
    create(@template, token: "unrelated")
    output, status = run_app(@linked, "--skip-server")
    refute status.success?, output
    assert_includes output, "Refusing unverified template"
    assert_equal ["unrelated"], tokens(@template)
    refute_includes names, @target
  end

  def test_seeded_template_reuses_only_seed_rows_and_honors_maintenance
    create(@source, token: "personal")
    assert_includes run_ok(@linked, "--skip-server"), "Built seeded template"
    assert_equal ["seeded"], tokens(@target)
    connection(@target) { |db| db.exec("UPDATE resources SET token='edited'") }
    assert_empty run_ok(@linked, "--agent-hook")
    run_ok(@linked, "archive")
    refute_includes run_ok(@linked, "--skip-server"), "Built seeded template"
    assert_equal ["seeded"], tokens(@target)
    old = template_oid
    run_ok(@linked, "template:refresh")
    refute_equal old, template_oid
    run_ok(@linked, "template:remove")
    refute_includes names, @template
    assert_equal ["seeded"], tokens(@target)
    assert_equal ["personal"], tokens(@source)
  end

  def test_failed_seed_leaves_previous_cache_and_seed_dependency_changes_rebuild
    File.write(File.join(@linked, "colors.txt"), "green")
    File.open(File.join(@linked, "config/worktree.yml"), "a") { |f| f.puts "seed_dependencies: [colors.txt]" }
    run_ok(@linked, "--skip-server")
    run_ok(@linked, "archive")
    old = template_oid
    path = File.join(@linked, "db/seeds.rb")
    File.write(path, "raise 'cannot seed' if Rails.env.development?")
    before = names.sort
    out, status = run_app(@linked, "--skip-server")
    refute status.success?, out
    assert_includes out, "cannot seed"
    assert_equal before, names.sort
    assert_equal old, template_oid
    File.write(path, "Resource.create!(token: File.read('colors.txt')) if Rails.env.development?")
    run_ok(@linked, "--skip-server")
    assert_equal ["green"], tokens(@target)
    run_ok(@linked, "archive")
    File.write(File.join(@linked, "colors.txt"), "blue")
    assert_includes run_ok(@linked, "--skip-server"), "Built seeded template"
    assert_equal ["blue"], tokens(@target)
  end

  def test_explicit_seed_requires_split_then_provisions_the_copy
    File.open(File.join(@linked, "config/worktree.yml"), "a") { |f| f.puts "seed: true" }
    out, status = run_app(@linked, "--skip-server")
    refute status.success?, out
    assert_includes out, "db/railtree_seeds.rb"
    File.write(File.join(@linked, "db/railtree_seeds.rb"), "Resource.create!(token: 'common')")
    run_ok(@linked, "--skip-server")
    assert_equal %w[common seeded], tokens(@target).sort
    run_ok(@linked, "archive")
    run_ok(@linked, "--skip-server")
    assert_equal %w[common seeded], tokens(@target).sort
  end

  def test_seeded_clone_refuses_unprepared_cleanup_and_callback_failure
    before = names.sort
    out, status = run_app(@linked, "--skip-server", env: { "CALLBACK" => "yes" })
    refute status.success?, out
    assert_includes out, "prepare_primary_clone"
    assert_equal before, names.sort
    out, status = run_app(@linked, "--skip-server", env: { "CALLBACK" => "yes", "PREPARE_CLONE" => "reject" })
    refute status.success?, out
    refute_includes names, @target
    refute names.any? { |db| db.start_with?("railtree_stage_") }
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    run_ok(@linked, "--skip-server", env:)
    run_ok(@linked, "archive", env:)
    assert_includes names, @template
  end

  def test_explicitly_safe_seeds_allow_cleanup_without_a_hook
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes" }
    run_ok(@linked, "--skip-server", env:)
    assert_equal ["seeded"], tokens(@target)
    run_ok(@linked, "--reset", "--skip-server", env:)
    assert_equal "setup\nseeded\nsetup\n", File.read(@events)
    remove_linked

    out, status = run_app(@main, "prune", env: { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" })
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
    assert_equal ["seeded"], tokens(@target)
    run_ok(@main, "prune", env:)
    assert_equal "setup\nseeded\nsetup\nseeded\n", File.read(@events)
    refute_includes names, @target
    assert_includes names, @template
  end

  def test_safe_seeds_require_the_original_template_source
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes" }
    run_ok(@linked, "--skip-server", env:)
    connection(@target) do |db|
      db.exec_params("UPDATE ar_internal_metadata SET value = $1 WHERE key = 'railtree_cloned_from'", [@source])
    end
    out, status = run_app(@linked, "archive", env:)
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
    assert_equal "setup\n", File.read(@events)
    assert_equal ["seeded"], tokens(@target)
  end

  def test_safe_seeds_require_explicit_opt_in_at_copy_time
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes" }
    out, status = run_app(@linked, "--skip-server", env: env.merge("SAFE_SEEDS" => "true"))
    refute status.success?, out
    assert_includes out, "prepare_primary_clone"
    run_ok(@linked, "--skip-server")
    out, status = run_app(@linked, "archive", env:)
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
    assert_equal ["seeded"], tokens(@target)
  end

  def test_safe_seeds_do_not_authorize_main_clones
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes" }
    create(@source, token: "shared")
    out, status = run_app(@linked, "--database-strategy=clone", "--skip-server", env:)
    refute status.success?, out
    assert_includes out, "prepare_primary_clone"
    refute_includes names, @target
    run_ok(@linked, "--database-strategy=clone", "--skip-server", env: { "SAFE_SEEDS" => "yes" })
    out, status = run_app(@linked, "archive", env:)
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
    assert_equal ["shared"], tokens(@target)
    assert_equal ["shared"], tokens(@source)
  end

  def test_safe_seeds_do_not_bypass_a_configured_preparation_hook
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes", "PREPARE_CLONE" => "reject" }
    out, status = run_app(@linked, "--skip-server", env:)
    refute status.success?, out
    assert_includes out, "prepare_primary_clone failed"
    refute_includes names, @target
    run_ok(@linked, "--skip-server", env: env.merge("PREPARE_CLONE" => "yes"))
    assert_equal ["detached"], tokens(@target)
    out, status = run_app(@linked, "archive", env: env.except("PREPARE_CLONE"))
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
  end

  def test_seeded_modes_reject_unsafe_settings
    assert_raises(Railtree::Error) do
      Railtree::Config.new(@main, "name" => @app, "database_strategy" => "seeded", "clone_roles" => ["queue"])
    end
    assert_raises(Railtree::Error) do
      Railtree::Config.new(@main, "name" => @app, "seed_dependencies" => ["../outside"])
    end
  end

  def test_status_refresh_expiry_and_dependency_directories
    inputs = File.join(@linked, "palette")
    FileUtils.mkdir_p(File.join(inputs, "nested"))
    add_settings("seed_dependencies: [palette]\ntemplate_max_age: 7d")
    assert_includes run_ok(@linked, "template:status"), "missing"
    refute_includes names, @template
    run_ok(@linked, "template:refresh")
    assert_includes run_ok(@linked, "template:status"), "current"
    old = template_oid
    File.write(File.join(inputs, "nested/colors.csv"), "blue")
    assert_includes run_ok(@linked, "template:status"), "stale"
    assert_equal old, template_oid
    run_ok(@linked, "template:refresh")
    refute_equal old, template_oid
    tag = @admin.exec_params("SELECT shobj_description(oid,'pg_database') FROM pg_database WHERE datname=$1", [@template]).getvalue(0, 0)
    expired = tag.sub(/:\d+:([0-9a-f]{64})\z/, ':1:\1')
    @admin.exec("COMMENT ON DATABASE #{@admin.quote_ident(@template)} IS #{@admin.escape_literal(expired)}")
    assert_includes run_ok(@linked, "template:status"), "expired"
    refute_includes names, @target
    assert_includes run_ok(@linked, "--skip-server"), "Built seeded template"
    assert_includes run_ok(@linked, "template:status"), "current"
  end

  def test_override_only_fills_missing_databases_and_reset_rebuilds_from_selected_data
    create(@source, token: "local")
    run_ok(@linked, "--database-strategy=clone", "--skip-server")
    assert_equal ["local"], tokens(@target)
    run_ok(@linked, "--skip-server")
    assert_equal ["local"], tokens(@target)
    refute_includes names, @template
    run_ok(@linked, "--reset", "--skip-server")
    assert_equal ["seeded"], tokens(@target)
    oid = template_oid
    run_ok(@linked, "--database-strategy=fresh", "--reset", "--skip-server")
    assert_equal ["seeded"], tokens(@target)
    assert_equal oid, template_oid
    assert_equal ["local"], tokens(@source)
  end

  def test_fresh_reset_after_one_time_copy_honors_cleanup_then_clears_clone_protection
    path = File.join(@linked, "config/worktree.yml")
    File.write(path, File.read(path).sub("database_strategy: seeded", "database_strategy: fresh"))
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    run_ok(@linked, "--database-strategy=seeded", "--skip-server", env:)
    out, status = run_app(@linked, "--reset", "--skip-server", env: env.merge("CALLBACK" => "fail"))
    refute status.success?, out
    assert_includes out, "callback failed"
    assert_equal ["detached"], tokens(@target)

    run_ok(@linked, "--reset", "--skip-server", env:)
    assert_equal ["seeded"], tokens(@target)
    run_ok(@linked, "archive", env: { "CALLBACK" => "yes" })
    refute_includes names, @target
    assert_includes names, @template
  end

  def test_invalid_reset_preserves_all_databases_and_never_invokes_cleanup
    run_ok(@linked, "--database-strategy=fresh", "--skip-server")
    create(@source, "production", token: "private")
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    path = File.join(@linked, "config/worktree.yml")
    original = File.read(path)
    clone = original.sub("seeded", "clone")
    snapshot = -> { @admin.exec("SELECT datname, oid FROM pg_database ORDER BY datname").values }
    before = snapshot.call
    [
      [original + "seed: true\n", env, "db/railtree_seeds.rb"],
      [original + "seed_dependencies: [missing]\n", env, "Missing template dependency"],
      [original, env.except("PREPARE_CLONE"), "prepare_primary_clone"],
      [clone.sub("queue, cable", "queue, cable, unknown") + "clone_roles: [unknown]\n", env, "Cannot clone unknown"],
      [clone, env.except("PREPARE_CLONE"), "prepare_primary_clone"],
      [clone, env, "environment metadata"]
    ].each do |settings, variables, error|
      File.write(path, settings)
      output, status = run_app(@linked, "--reset", "--skip-server", env: variables)
      refute status.success?, output
      assert_includes output, error
      assert_equal before, snapshot.call
      assert_equal "setup\n", File.read(@events)
      assert File.exist?(Railtree::Setup.marker_path(@tree, config))
    end
    assert_equal ["seeded"], tokens(@target)
  end

  def test_archive_releases_clone_protection_before_fresh_setup
    path = File.join(@linked, "config/worktree.yml")
    File.write(path, File.read(path).sub("database_strategy: seeded", "database_strategy: fresh"))
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    run_ok(@linked, "--database-strategy=seeded", "--skip-server", env:)
    marker = @tree.git_path("#{@app}-instance")
    registration = -> { JSON.parse(File.read(File.join(@tree.common_dir, "#{@app}-worktrees.json"))).fetch(@linked) }
    original = registration.call
    out, status = run_app(@linked, "archive", env: env.merge("CALLBACK" => "fail"))
    refute status.success?, out
    assert_equal original, registration.call
    assert_equal original["instance"], File.read(marker)
    run_ok(@linked, "archive", env:)
    assert_match Railtree::Registry::UUID, File.read(marker)
    assert_equal original.merge("instance" => File.read(marker)), registration.call
    run_ok(@linked, "archive", env:)
    run_ok(@linked, "--skip-server", env:)
    run_ok(@linked, "archive", env:)
    refute_includes names, @target
    assert_equal "setup\ndetached\ndetached\nsetup\nseeded\n", File.read(@events)
  end

  def test_copy_setup_without_pruning_tracks_only_new_empty_writers_for_reset
    File.write(File.join(@linked, "config/worktree.yml"), "name: #{@app}\ndatabase_strategy: seeded\n")
    File.unlink(File.join(@linked, "db/queue_schema.rb"))
    queue = database("development_queue")
    run_ok(@linked, "--skip-server")
    run_ok(@linked, "--reset", "--skip-server")
    assert table?(queue, "ar_internal_metadata")
    refute File.exist?(File.join(@tree.common_dir, "#{@app}-worktrees.json"))
    @admin.exec("DROP DATABASE #{@admin.quote_ident(queue)}")
    create(queue, nil)
    run_ok(@linked, "--skip-server")
    refute table?(queue, "ar_internal_metadata")
    out, status = run_app(@linked, "--reset", "--skip-server")
    refute status.success?, out
    assert_includes out, "environment metadata"
    assert_equal ["seeded"], tokens(@target)
  end

  def test_creation_settings_are_used_for_builds_and_invalidate_the_template
    path = File.join(@linked, "config/database.yml")
    original = File.read(path)
    create(@source, token: "personal")
    File.write(path, original.sub("primary:", "primary:\n    template: #{@source}"))
    output, status = run_app(@linked, "template:refresh")
    refute status.success?, output
    assert_includes output, "designated PostgreSQL template"
    refute_includes names, @template
    options = "primary:\n    template: template0\n    encoding: LATIN1\n    locale_provider: libc\n    locale: C"
    File.write(path, original.sub("primary:", options))
    run_ok(@linked, "--skip-server")
    [@template, @target].each do |name|
      result = @admin.exec_params("SELECT pg_encoding_to_char(encoding) FROM pg_database WHERE datname = $1", [name])
      assert_equal "LATIN1", result.getvalue(0, 0)
    end
    %w[template locale_provider locale].each do |key|
      File.write(path, original.sub("primary:", options.sub(/\n    #{key}: .+/, "")))
      assert_includes run_ok(@linked, "template:status"), "stale"
    end
  end

  def test_reset_without_pruning_checks_cleanup_and_does_not_enroll_the_checkout
    path = File.join(@linked, "config/worktree.yml")
    File.write(path, File.read(path).sub("prune: true", "prune: false"))
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    run_ok(@linked, "--skip-server", env:)
    connection(@target) { |db| db.exec("UPDATE resources SET token = 'edited'") }
    out, status = run_app(@linked, "--skip-server", "--reset", env: env.merge("CALLBACK" => "fail"))
    refute status.success?, out
    assert_includes out, "callback failed"
    assert_equal ["edited"], tokens(@target)
    run_ok(@linked, "--skip-server", "--reset", env:)
    assert_equal ["detached"], tokens(@target)
    refute File.exist?(File.join(@tree.common_dir, "#{@app}-worktrees.json"))
  end

  def test_missing_configured_dependency_fails_closed
    add_settings("seed_dependencies: [missing.csv]")
    output, status = run_app(@linked, "--skip-server")
    refute status.success?, output
    assert_includes output, "Missing template dependency"
    refute_includes names, @template
    refute_includes names, @target
  end

  def test_failed_refresh_keeps_the_old_template_and_checkout
    run_ok(@linked, "--skip-server")
    old = template_oid
    File.write(File.join(@linked, "db/seeds.rb"), "raise Interrupt")
    before = names.sort
    output, status = run_app(@linked, "template:refresh")
    refute status.success?, output
    assert_equal before, names.sort
    assert_equal old, template_oid
    assert_equal ["seeded"], tokens(@target)
  end

  def test_template_does_not_participate_in_pruning_or_cleanup_retries
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    run_ok(@linked, "--skip-server", env:)
    remove_linked
    before = names.sort
    output, status = run_app(@main, "prune", env: env.merge("CALLBACK" => "fail"))
    refute status.success?, output
    assert_includes output, "callback failed"
    assert_equal before, names.sort
    run_ok(@main, "prune", env:)
    assert_includes names, @template
    refute_includes names, @target
  end

  def test_application_owned_primary_and_files_are_published_only_after_restore
    script = <<~'RUBY'
      require "railtree/seeded_template"
      class Covers
        def capture(connection, directory)
          File.write(File.join(directory, "title"), connection.select_value("SELECT token FROM resources"))
          ENV["FAIL"] != "capture"
        end

        def restore(connection, directory)
          title = File.read(File.join(directory, "title"))
          File.write("title", title)
          ENV["FAIL"] != "restore"
        end
      end
      original = ActiveRecord::Base.connection_db_config
      begin
        Railtree::SeededTemplate.prepare!(primary: (original unless ENV["FAIL"] == "primary"), destination: ENV.fetch("EXPECTED"),
          name: ENV.fetch("APP_NAME"), artifacts: Covers.new)
      ensure
        raise "Wrong connection" unless original == ActiveRecord::Base.connection_db_config
      end
    RUBY
    run = ->(failure = nil, expected = @target) do
      env = { "APP_NAME" => @app, "EXPECTED" => expected, "FAIL" => failure }
      run_app(@linked, "runner", script, env:, script: "bin/rails")
    end
    directory = File.join(@tree.common_dir, "#{@template}-*")
    output, status = run.call("primary")
    refute status.success?, output
    assert_includes output, "expected isolated destination"
    output, status = run.call(nil, @source)
    refute status.success?, output
    assert_includes output, "isolated PostgreSQL"
    output, status = run.call("capture")
    refute status.success?, output
    assert_includes output, "capture failed"
    assert_empty Dir[directory]
    refute_includes names, @template
    output, status = run.call("restore")
    refute status.success?, output
    assert_includes output, "restore failed"
    refute_includes names, @target
    assert_equal 1, Dir[directory].size
    oid = template_oid
    output, status = run.call
    assert status.success?, output
    assert_equal oid, template_oid
    assert_equal ["seeded"], tokens(@target)
    assert_equal "seeded", File.read(File.join(@linked, "title"))
    run_ok(@linked, "template:remove")
    assert_empty Dir[directory]
  end

  def test_bad_template_settings_are_rejected
    [ { "seed_dependencies" => ["../outside"] }, { "seed_dependencies" => ["/tmp"] },
      { "seed_dependencies" => "lib" }, { "template_max_age" => "0d" },
      { "template_max_age" => "never" }, { "database_strategy" => "schema" },
      { "external_databases" => ["primary"] }, { "setup_command" => ["bin/custom"] } ].each do |settings|
      assert_raises(Railtree::Error) do
        Railtree::Config.new(@main, { "name" => @app, "database_strategy" => "seeded" }.merge(settings))
      end
    end
  end

  private
    def add_settings(text)
      File.open(File.join(@linked, "config/worktree.yml"), "a") { |file| file.puts text }
    end

    def template_oid
      @admin.exec_params("SELECT oid FROM pg_database WHERE datname=$1", [@template]).getvalue(0, 0)
    end

    def configure(root)
      File.open(File.join(root, "config/worktree.yml"), "a") do |f|
        f.puts "database_strategy: seeded"
      end
      File.write(File.join(root, "db/schema.rb"), <<~RUBY)
        ActiveRecord::Schema[8.0].define do
          create_table :resources do |t|
            t.string :token
          end
        end
      RUBY
      File.write(File.join(root, "db/seeds.rb"), "Resource.create!(token: 'seeded') if Rails.env.development?\n")
    end

    def table?(name, table)
      connection(name) { |db| db.exec_params("SELECT to_regclass($1)", [table]).getvalue(0, 0) }
    end

    def tokens(name)
      connection(name) { |db| db.exec("SELECT token FROM resources").column_values(0) }
    end
end
