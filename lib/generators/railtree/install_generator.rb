require "json"
require "rails/generators"

module Railtree
  module Generators
    class InstallGenerator < Rails::Generators::Base
      source_root File.expand_path("templates", __dir__)

      class_option :app_name, type: :string, desc: "Application name (defaults to the directory name)"
      class_option :portless, type: :boolean, default: false, desc: "Use Portless instead of local ports"
      class_option :prune, type: :boolean, default: false, desc: "Prune registered PostgreSQL databases"
      class_option :orca, type: :boolean, default: false, desc: "Add Orca setup hooks"
      class_option :codex, type: :boolean, default: false, desc: "Add a Codex environment"
      class_option :claude, type: :boolean, default: false, desc: "Add a Claude Code session hook"

      # CLAUDE_PROJECT_DIR can name the main checkout. Find the app from the session directory.
      CLAUDE_HOOK = %q(ruby -rjson -rpathname -e 'dir = Pathname(JSON.parse($stdin.read).fetch("cwd")).realpath; ) +
        %q(dir.ascend { |path| script = path.join("bin/worktree"); exec(script.to_s, "--agent-hook") if script.executable?; break if path.join(".git").exist? }')

      def worktree_config
        unless app_name.match?(/\A[a-z][a-z0-9_]*\z/)
          raise Thor::Error, "Choose --app-name starting with a letter and using lowercase letters, digits and underscores."
        end
        install_template "worktree.yml.tt", "config/worktree.yml"
      end

      def bin_script
        return unless install_template("bin/worktree.tt", "bin/worktree")
        chmod "bin/worktree", 0o755
      end

      def orca
        install_template "orca.yaml.tt", "orca.yaml" if options[:orca]
      end

      def codex
        install_template "environment.toml.tt", ".codex/environments/environment.toml" if options[:codex]
      end

      def claude
        return unless options[:claude]

        install_template "worktreeinclude.tt", ".worktreeinclude"
        settings_path = File.join(destination_root, ".claude/settings.json")
        settings = File.exist?(settings_path) ? JSON.parse(File.read(settings_path)) : {}
        session_start = ((settings["hooks"] ||= {})["SessionStart"] ||= [])
        return say_status(:identical, ".claude/settings.json", :blue) if session_start.to_s.include?("--agent-hook")

        session_start << { "matcher" => "startup",
          "hooks" => [ { "type" => "command", "command" => CLAUDE_HOOK, "timeout" => 900 } ] }
        create_file ".claude/settings.json", JSON.pretty_generate(settings) + "\n", force: true
      end

      def gitignore
        return unless options[:claude] && File.exist?(File.join(destination_root, ".gitignore"))
        return if File.read(File.join(destination_root, ".gitignore")).include?("/.claude/worktrees/")

        append_to_file ".gitignore", "\n# Claude Code worktrees.\n/.claude/worktrees/\n"
      end

      def instructions
        say "Run bin/worktree in a linked checkout. Customize setup and startup in config/worktree.yml."
        say "For custom authentication cookies, use Railtree.suffixed(:session_id)."
        say Portless::INSTALLATION if options[:portless]
        say "Pruning requires local PostgreSQL and conventional Railtree names. List additional development roles in config/worktree.yml." if options[:prune]
      end

      private
        def install_template(source, destination)
          path = File.join(destination_root, destination)
          if File.exist?(path) || File.symlink?(path)
            say_status :preserve, destination, :blue
            return false
          end
          template source, destination
          true
        end

        def app_name
          options[:app_name] || File.basename(destination_root).downcase.gsub(/[^a-z0-9]+/, "_")
        end
    end
  end
end
