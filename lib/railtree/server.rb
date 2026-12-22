require "socket"
require_relative "../railtree"

module Railtree
  module Server
    # Keep existing bin/dev wrappers working without exec'ing them recursively.
    def self.run(root, arguments)
      Dir.chdir(root) do
        config = Config.load(root)
        start(config, GitWorktree.new(root), [ "./bin/rails", "server", *arguments ])
      end
    rescue Error => error
      abort error.message
    end

    def self.start(config, worktree, command)
      if config.portless?
        Portless.run(config.service_name(worktree), *command)
      else
        port = config.port(worktree)
        check_port(port)
        exec({ "PORT" => port.to_s }, *command)
      end
    end

    def self.check_port(port)
      TCPServer.new("127.0.0.1", port).close
    rescue Errno::EADDRINUSE, Errno::EACCES
      raise Error, "Port #{port} is unavailable. Set PORT to another port and retry bin/worktree."
    end
  end
end
