require "yaml"

module Railtree
  # Settings shared by the bin scripts and the Railtie. Plain YAML so setup can read it before
  # Bundler has loaded Rails.
  class Config
    FILE = "config/worktree.yml"
    MASTER_KEY = "config/master.key"

    attr_reader :clone_databases
    attr_reader :root, :name, :databases, :link_files, :notes, :external_databases, :setup_command, :server_command

    def self.load(root)
      path = File.join(root, FILE)
      raise Error, "Missing #{FILE}. Run bin/rails generate railtree:install." unless File.file?(path)

      new(root, YAML.safe_load_file(path) || {})
    end

    def initialize(root, settings = {})
      @root = root
      @name = settings.fetch("name") { raise Error, "#{FILE} must define name" }.to_s
      raise Error, "#{FILE} name must contain only lowercase letters, digits, and underscores" unless @name.match?(/\A[a-z][a-z0-9_]*\z/)

      @databases = Array(settings.fetch("databases", []))
      @external_databases = Array(settings.fetch("external_databases", []))
      @database = settings.fetch("database", true)
      @portless = settings.fetch("portless", false)
      @setup_command = settings["setup_command"]
      @server_command = settings["server_command"]
      [ @setup_command, @server_command ].compact.each do |command|
        unless command.is_a?(Array) && command.any? && command.all?(String)
          raise Error, "Use an array of command arguments for setup_command and server_command."
        end
      end
      @link_files = Array(settings.fetch("link_files", [ MASTER_KEY ]))
      @require_master_key = settings.fetch("require_master_key", false)
      @seed = settings.fetch("seed", false)
      @prune = settings["prune"] == true
      raise Error, "Pruning requires Railtree database isolation" if @prune && !@database
      @clone_databases = settings.fetch("clone_databases", [])
      unless @clone_databases.is_a?(Array) && @clone_databases.all? { |role| role.is_a?(String) && role.match?(/\A[a-z0-9_]+\z/) }
        raise Error, "Use a list of development roles for clone_databases, e.g. [primary]."
      end
      if clone_databases.any?
        raise Error, "Cloning requires Railtree database isolation" unless database?
        raise Error, "Cannot combine clone_databases with setup_command" if setup_command
        raise Error, "Cannot clone external databases" if (clone_databases & external_databases).any?
        if prune? && (clone_databases - ["primary"] - databases).any?
          raise Error, "List additional cloned roles in databases when pruning is enabled"
        end
      end
      @clone_busy_databases = settings.fetch("clone_busy_databases", true)
      @notes = Array(settings.fetch("notes", []))
    end

    # Portless hostnames cannot contain underscores.
    def service_name(worktree)
      worktree.service_name(name.tr("_", "-"))
    end

    def require_master_key? = @require_master_key
    def seed? = @seed
    def prune? = @prune
    def database? = @database
    def clone_busy_databases? = @clone_busy_databases
    def portless? = @portless

    def port(worktree)
      default = worktree.linked? ? 10_000 + GitWorktree.identity_for(worktree.app_root)[-8, 8].to_i(16) % 20_000 : 3000
      port = Integer(ENV.fetch("PORT", default).to_s, 10, exception: false)
      raise Error, "PORT must be between 1 and 65535" unless (1..65535).cover?(port)
      port
    end

    def url(worktree)
      portless? ? Portless.url(service_name(worktree)) : "http://localhost:#{port(worktree)}"
    end

    # Database name for an environment and role, isolated by worktree identity when given one.
    def database(environment, role = nil, identity: nil)
      [ name, identity, environment, (role.to_s unless role.nil? || role.to_s == "primary") ].compact.join("_")
    end
  end
end
