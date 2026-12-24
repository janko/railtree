# Scripts that run before Rails, such as bin/worktree or a server launcher, require
# railtree/setup or railtree/server. Those leave this file for Bundler.require,
# which then finds Rails loaded and registers the Railtie.
require_relative "railtree/core"
require_relative "railtree/railtie" if defined?(Rails::Railtie)
