require "test_helper"
require "open3"
require_relative "support/postgresql"

# Exercise real Rails templates, including bin/setup and the generator's
# bin/worktree, using the current test bundle instead of downloading one per app.
class GeneratedAppTest < Minitest::Test
  include RepositoryFixture

  def test_stock_sqlite
    generate
    prepare
    assert File.file?(File.join(@linked, "storage/development.sqlite3"))
    assert File.file?(File.join(@linked, "storage/test.sqlite3"))
    refute File.exist?(File.join(@main, "storage/development.sqlite3"))
    run_ok(@linked, "bin/rails", "db:migrate")
  end

  def test_api_without_active_record
    generate("--api", "--skip-active-record")
    refute YAML.safe_load_file(File.join(@main, "config/worktree.yml")).fetch("database")
    prepare
    run_ok(@linked, "bin/rails", "runner", 'abort if defined?(ActiveRecord::Base) || Rails.application.middleware.any? { |m| m.name.include?("Session::") }')
  end

  def test_postgresql
    socket = PostgreSQL.start
    skip "PostgreSQL tools unavailable" unless socket
    generate("--database=postgresql", connection: "host: #{socket}\n  username: rw_test\n  port: 5432")
    prepare
    check_server_databases
  end

  def test_mysql
    with_mysql do |socket|
      generate("--database=trilogy", connection: "socket: #{socket}\n  username: root")
      prepare
      check_server_databases
    end
  end

  private
    def generate(*options, connection: nil)
      @env = ENV.keys.grep(/\A(?:PG|MYSQL|.*DATABASE_URL\z)/).to_h { |key| [ key, nil ] }
      @env.merge!("RAILS_ENV" => "development", "RAILS_MASTER_KEY" => nil, "PORT" => nil,
        "PORTLESS_URL" => nil, "BUNDLE_GEMFILE" => Bundler.default_gemfile.to_s)
      run_ok(@directory, RbConfig.ruby, Gem.bin_path("railties", "rails"), "new", "main",
        "--minimal", "--skip-bundle", "--skip-git", "--skip-bootsnap", "--skip-asset-pipeline", *options)
      if connection
        path = File.join(@main, "config/database.yml")
        yaml = File.read(path).gsub(/^  (host|socket|username|password|port):.*\n/, "")
        File.write(path, yaml.sub("default: &default", "default: &default\n  #{connection}"))
      end
      original = File.read(File.join(@main, "bin/dev")) if File.exist?(File.join(@main, "bin/dev"))
      run_ok(@main, "bin/rails", "generate", "railtree:install")
      assert_equal original, File.read(File.join(@main, "bin/dev")) if original
      git(@main, "add", "app", "bin", "config", "Rakefile", "Gemfile", ":!config/master.key")
      git(@main, "add", "db") if File.directory?(File.join(@main, "db"))
      git(@main, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
        "commit", "-qm", "Generated app")
      git(@linked, "checkout", "--detach", "main")
    end

    def prepare
      output = run_ok(@linked, "bin/worktree", "--skip-server")
      assert_match %r{App URL: http://localhost:\d+}, output
      assert_empty run_ok(@linked, "bin/worktree", "--agent-hook")
    end

    def check_server_databases
      identity = Railtree::GitWorktree.new(@linked).identity
      %w[development test].each do |env|
        @env["RAILS_ENV"] = env
        output = run_ok(@linked, "bin/rails", "runner", 'puts ActiveRecord::Base.connection.current_database')
        assert_equal "main_#{identity}_#{env}", output.lines.last.strip
      end
    end

    def run_ok(directory, *command)
      output, status = Open3.capture2e(@env, *command, chdir: directory)
      assert status.success?, "#{command.first} failed: #{output}"
      output
    end

    def with_mysql
      unless system("mysqld", "--no-defaults", "--version", out: File::NULL)
        ENV["CI"] ? flunk("MySQL server tools missing") : skip("MySQL server tools missing")
      end
      Dir.mktmpdir("rtmysql", "/tmp") do |dir|
        socket = File.join(dir, "mysql.sock")
        log = File.join(dir, "mysql.log")
        command = [ "mysqld", "--no-defaults", "--datadir=#{dir}/data", "--log-error=#{log}",
          "--socket=#{socket}", "--pid-file=#{dir}/mysql.pid", "--mysqlx=OFF", "--skip-networking" ]
        assert system(*command, "--initialize-insecure"), File.read(log)
        pid = Process.spawn(*command)
        begin
          200.times do
            break if File.socket?(socket) && File.read(log).include?("ready for connections")
            sleep 0.1
          end
          assert File.socket?(socket), File.read(log)
          yield socket
        ensure
          unless Process.waitpid(pid, Process::WNOHANG)
            Process.kill("TERM", pid)
            Process.waitpid(pid)
          end
        end
      end
    end
end
