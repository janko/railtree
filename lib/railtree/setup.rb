require "fileutils"
require_relative "../railtree"

module Railtree
  # Prepares a checkout for development (bin/worktree). Orca, Codex, and Claude Code run it when
  # they create a worktree; it is also safe to rerun by hand.
  #
  #   --skip-server  prepare only, do not exec bin/dev
  #   --reset        rebuild development and test databases instead of seeding
  #   --agent-hook   for agent session hooks: only act in a linked worktree that has not been set
  #                  up yet, send progress to stderr and a short summary to stdout
  class Setup
    # Keep the marker shared with checkouts prepared before the Railtree rename.
    MARKER = "rails_worktree-setup"

    attr_reader :root, :config, :worktree, :environment

    def initialize(root, environment: ENV)
      @root = File.expand_path(root)
      @environment = environment
    end

    def run(arguments)
      action = arguments.find { |argument| %w[prune archive].include?(argument) }
      if action
        raise Error, "Usage: bin/worktree #{action}" unless arguments.one?
        raise Error, "Worktree cleanup requires development" unless development?
      end
      arguments = arguments.dup
      agent_hook = arguments.delete("--agent-hook")
      reset = arguments.include?("--reset")
      skip_server = agent_hook || arguments.include?("--skip-server")

      Dir.chdir(root) do
        @config = Config.load(root)
        @worktree = GitWorktree.new(root)
        raise Error, "Only a linked worktree can be archived" if action == "archive" && !worktree.linked?
        return if agent_hook && !needs_agent_setup?

        summary = $stdout
        $stdout = $stderr if agent_hook

        with_checkout_lock(action) do
          return if agent_hook && !needs_agent_setup?
          link_files if development?
          if action
            cleanup(action)
            FileUtils.rm_f(worktree.git_path(MARKER)) if action == "archive"
            return
          end
          prepare(reset:)
        end
        report(summary)

        unless skip_server
          puts "\n== Starting development server =="
          $stdout.flush
          exec "bin/dev"
        end
      ensure
        $stdout = STDOUT
      end
    rescue Error => error
      abort error.message
    end

    private
      def development?
        environment.fetch("RAILS_ENV", environment.fetch("RACK_ENV", "development")) == "development"
      end

      def linked_development?
        development? && worktree.linked?
      end

      def needs_agent_setup?
        linked_development? && !File.exist?(worktree.git_path(MARKER))
      end

      # Do not hold the shared registry lock during migrations or seeding.
      def with_checkout_lock(action)
        return yield unless linked_development? && (action == "archive" || (config.prune? && !action))

        File.open(worktree.git_path("#{config.name}-setup.lock"), "a") do |lock|
          raise Error, "Cannot lock worktree setup" unless lock.flock(File::LOCK_EX)
          yield
        end
      end

      def cleanup(action)
        require_relative "registry"
        registry = Registry.new(worktree, config)
        targets = registry.run(action)
        return if targets.empty?

        runner = 'require "railtree/databases"; Railtree::Databases.run(ARGV.fetch(0))'
        success = system({ "RAILS_ENV" => "development" }, "bin/rails", "runner", runner, action, out: :err)
        if action == "prepare"
          # A failed boot can be tolerated only if this instance owns its registration.
          if registry.run(action).include?(worktree.root)
            raise Error, "Previous checkout cleanup failed. Resolve the problem and retry bin/worktree."
          end
          warn "Orphan cleanup failed. Retry bin/worktree prune." unless success
        elsif !success
          raise Error, "Worktree #{action} failed"
        end
      end

      def prepare(reset:)
        @app_url = Portless.url(config.service_name(worktree)) if development?
        cleanup("prepare") if config.prune? && linked_development?

        # Child processes inherit file descriptors, so send their output where ours goes.
        out = $stdout.equal?($stderr) ? :err : :out
        setup_environment = linked_development? ? { "SKIP_TEST_DATABASE" => "1" } : {}
        test_environment = { "RAILS_ENV" => "test" }
        if config.prune? && linked_development?
          setup_environment["RAILTREE_SETUP"] = test_environment["RAILTREE_SETUP"] = worktree.identity
        end
        command(setup_environment, "bin/setup", "--skip-server", *("--reset" if reset), out:)
        command("bin/rails", "db:seed", out:) if config.seed? && !reset
        command(test_environment, "bin/rails", reset ? "db:reset" : "db:prepare", out:) if linked_development?

        FileUtils.touch(worktree.git_path(MARKER)) if linked_development?
      end

      def link_files
        key_from_environment = !environment["RAILS_MASTER_KEY"].to_s.empty?
        config.link_files.each do |file|
          next if file == Config::MASTER_KEY && key_from_environment

          worktree.link_file(file)
        end

        if config.require_master_key? && !key_from_environment && !File.file?(Config::MASTER_KEY)
          raise Error, "Missing credentials key. Restore #{Config::MASTER_KEY} in the main checkout and rerun bin/worktree, " \
            "or set RAILS_MASTER_KEY. Existing worktree keys and symlinks are never overwritten."
        end
      end

      def command(*arguments, out:)
        system(*arguments, out:) || raise(Error, "#{arguments.grep(String).join(" ")} failed")
      end

      def report(io)
        return unless development?

        identity = worktree.identity if worktree.linked?
        io.puts
        io.puts "Development database: #{config.database("development", identity:)}"
        config.databases.each do |role|
          io.puts "Development #{role} database: #{config.database("development", role, identity:)}"
        end
        io.puts "Test database: #{config.database("test", identity:)}"
        io.puts "App URL: #{@app_url}"
        io.puts "Start Rails: bin/dev"
        config.notes.each { |note| io.puts note }
      end
  end
end
