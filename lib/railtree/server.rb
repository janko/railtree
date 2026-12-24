require "socket"
require_relative "core"

module Railtree
  module Server
    def self.start(config, worktree, command)
      if config.portless?
        Portless.run(config.service_name(worktree), *command)
      else
        port = config.port(worktree)
        check_port(port)
        exec({ "PORT" => port.to_s }, *command)
      end
    end

    # The port of the checkout at root, for a launcher that binds it itself.
    def self.port(root = Dir.pwd)
      Config.load(root).port(GitWorktree.new(root))
    end

    def self.check_port(port)
      TCPServer.new("127.0.0.1", port).close
    rescue Errno::EADDRINUSE, Errno::EACCES
      raise Error, "Port #{port} is unavailable. Set PORT to another port and retry bin/worktree."
    end
  end
end
