require "test_helper"
require "active_record"
require "railtree/database_configuration"

class DatabaseConfigurationTest < Minitest::Test
  include RepositoryFixture

  def setup
    super
    @tree = Railtree::GitWorktree.new(@linked)
    @identity = @tree.identity
    @config = Railtree::Config.new(@linked, "name" => "shop")
    @isolation = Railtree::DatabaseIsolation.new(@config, @tree)
    @env = ENV.to_h.select { |key, _| key.end_with?("DATABASE_URL") }
    @env.each_key { |key| ENV.delete(key) }
  end

  def teardown
    ENV.update(@env)
    super
  end

  def test_adapts_server_names_once_and_preserves_replicas_and_production
    %w[postgresql mysql2 trilogy].each do |adapter|
      base = { "adapter" => adapter, "database" => "shop_development", "pool" => 8 }
      original = {
        "development" => {
          "primary" => base,
          "reader" => base.merge("replica" => true),
          "queue" => base.merge("database" => "jobs"),
          "cache" => base.merge("database" => @config.database("development", "cache", identity: @identity))
        },
        "test" => base.merge("database" => "jobs"),
        "production" => base.merge("database" => "shop_live")
      }
      isolated = @isolation.apply(original)
      dev = isolated.fetch("development")
      assert_equal "shop_#{@identity}_development", dev["primary"]["database"]
      assert_equal dev["primary"]["database"], dev["reader"]["database"]
      assert_equal 8, dev["primary"]["pool"]
      assert_equal "jobs_#{@identity}_development", dev["queue"]["database"]
      assert_equal "jobs_#{@identity}_test", isolated["test"]["database"]
      assert_equal original["development"]["cache"], dev["cache"]
      assert_equal original["production"], isolated["production"]
      assert_equal "shop_development", base["database"]
    end
  end

  def test_distinct_names_cannot_collapse_onto_one_worktree_database
    %w[postgresql mysql2 trilogy].each do |adapter|
      writer = { "adapter" => adapter, "database" => "shop_development" }
      roles = { "primary" => writer, "jobs" => writer.merge("database" => "shop") }
      [ roles, roles.to_a.reverse.to_h ].each do |order|
        error = assert_raises(Railtree::Error) { @isolation.apply("development" => order) }
        assert_includes error.message, "development.primary"
        assert_includes error.message, "development.jobs"
      end
    end
  end

  def test_reserves_space_for_parallel_worker_suffixes_only_in_test
    { "postgresql" => 63, "mysql2" => 64, "trilogy" => 64 }.each do |adapter, limit|
      suffix = "_999999"
      base = "x" * (limit - suffix.bytesize - "_#{@identity}_test".bytesize)
      db = { "adapter" => adapter, "database" => base }
      name = @isolation.apply("test" => db).dig("test", "database")
      assert_equal limit, (name + suffix).bytesize
      [ 1, suffix.bytesize ].each do |extra|
        assert_raises(Railtree::Error) { @isolation.apply("test" => db.merge("database" => base + "x" * extra)) }
      end

      db["database"] = "x" * (limit - "_#{@identity}_development".bytesize)
      assert_equal limit, @isolation.apply("development" => db).dig("development", "database").bytesize
    end
  end

  def test_unmanaged_database_must_be_explicitly_shared
    raw = { "test" => { "catalog" => { "adapter" => "postgresql", "database" => "external", "database_tasks" => false } } }
    assert_raises(Railtree::Error) { @isolation.apply(raw) }
    config = Railtree::Config.new(@linked, "name" => "shop", "external_databases" => ["catalog"])
    assert_equal raw, Railtree::DatabaseIsolation.new(config, @tree).apply(raw)
  end

  def test_environment_urls_replace_only_their_own_role_when_allowed
    # Rails applies environment URLs to the current environment only.
    environment, ENV["RAILS_ENV"] = ENV["RAILS_ENV"], "test"
    env = ActiveRecord::ConnectionHandling::DEFAULT_ENV.call
    raw = { env => {
      "primary" => { "adapter" => "postgresql", "database" => "shop" },
      "catalog" => { "adapter" => "postgresql", "database" => "external", "database_tasks" => false } } }
    settings = { "name" => "shop", "external_databases" => ["catalog"] }
    strict = Railtree::DatabaseIsolation.new(Railtree::Config.new(@linked, settings), @tree)
    allowed = Railtree::DatabaseIsolation.new(Railtree::Config.new(@linked, settings.merge("database_urls" => true)), @tree)

    ENV["CATALOG_DATABASE_URL"] = "postgresql://replica.invalid/readonly"
    assert_raises(Railtree::Error) { strict.apply(raw) }
    isolated = allowed.apply(raw)
    resolved = ActiveRecord::DatabaseConfigurations.new(isolated).configs_for(env_name: env, include_hidden: true)
    assert_equal ["shop_#{@identity}_#{env}", "readonly"], resolved.map(&:database)

    ENV["CATALOG_DATABASE_URL"] += "?database_tasks=true"
    assert_raises(Railtree::Error) { allowed.apply(raw) }
  ensure
    ENV.delete("CATALOG_DATABASE_URL")
    ENV["RAILS_ENV"] = environment
  end

  def test_unsafe_or_ambiguous_database_configuration
    [ { "url" => "postgresql://localhost/shared" },
      { "adapter" => "postgresql", "database" => "x" * 60 },
      { "adapter" => "other", "database" => "shared" },
      { "adapter" => "sqlite3", "database" => "../shared.sqlite3" },
      { "adapter" => "sqlite3", "database" => "file:/tmp/shared.db" } ].each do |db|
      assert_raises(Railtree::Error) { @isolation.apply("test" => db) }
    end
    File.symlink(@main, File.join(@linked, "storage"))
    assert_raises(Railtree::Error) do
      @isolation.apply("test" => { "adapter" => "sqlite3", "database" => "storage/test.sqlite3" })
    end
  end
end
