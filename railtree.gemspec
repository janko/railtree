require_relative "lib/railtree/version"

Gem::Specification.new do |spec|
  spec.name = "railtree"
  spec.version = Railtree::VERSION
  spec.authors = [ "Justin Ko" ]
  spec.summary = "Run the same Rails app in parallel Git worktrees"
  spec.description = "Railtree gives each Git worktree its own databases, session cookies, and local URL. It automates setup for Orca, Claude Code, and Codex."
  spec.homepage = "https://github.com/justinko/rails_worktree"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  spec.metadata["source_code_uri"] = spec.homepage

  spec.files = Dir["lib/**/*", "README.md", "LICENSE"]
  spec.require_paths = [ "lib" ]

  spec.add_dependency "railties", ">= 8.0"
end
