require "digest"
require "fileutils"
require "pathname"

module Railtree
  class GitWorktree
    attr_reader :root, :app_root

    def initialize(root)
      @app_root = File.realpath(root)
      checkout = Pathname.new(@app_root).ascend.find { |dir| dir.join(".git").exist? }
      @root = checkout ? checkout.to_s : @app_root
    end

    def linked?
      git_paths.first != git_paths.last
    end

    # Registry entries outlive their directories, so accept an already canonical path.
    def self.identity_for(path)
      name = File.basename(path).downcase.gsub(/[^a-z0-9]+/, "_").sub(/\A_+/, "")[0, 12].sub(/_+\z/, "")
      "#{name.empty? ? "worktree" : name}_#{Digest::SHA256.hexdigest(path)[0, 8]}"
    end

    def identity = self.class.identity_for(root)

    def git_dir = File.realpath(git_paths.first)

    def common_dir
      raise Error, "Not a Git checkout: #{root}" unless git_paths.last
      File.realpath(git_paths.last)
    end

    def inventory
      output = git_output("worktree", "list", "--porcelain", "-z")
      records = output.split("\0\0").map { |record| record.split("\0") }
      unless output.end_with?("\0\0") && records.any? && records.all? { |record| record.first&.start_with?("worktree ") }
        raise Error, "Incomplete Git worktree inventory"
      end
      records
    end

    def service_name(base_name)
      linked? ? "#{identity.tr("_", "-")}.#{base_name}" : base_name
    end

    def link_file(relative_path)
      return false unless linked?

      destination = File.join(app_root, relative_path)
      return false if File.exist?(destination) || File.symlink?(destination)

      main = inventory.first
      return false if main.include?("bare")

      source = File.join(main.first.delete_prefix("worktree "), app_root.delete_prefix(root), relative_path)
      return false unless File.file?(source)

      FileUtils.mkdir_p(File.dirname(destination))
      File.symlink(source, destination)
      true
    end

    # Absolute path for per-worktree state inside the Git directory, e.g. setup markers.
    def git_path(name)
      git_output("rev-parse", "--path-format=absolute", "--git-path", name).chomp
    end

    private
      def git_paths
        @git_paths ||= if File.exist?(File.join(root, ".git"))
          git_output("rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir").lines.map(&:chomp)
        else
          [ nil, nil ]
        end
      end

      def git_output(*arguments)
        output = IO.popen([ "git", "-C", root, *arguments ], err: File::NULL, &:read)
        raise Error, "Cannot inspect Git worktree at #{root}; check that Git is installed and the checkout is intact" unless $?.success?

        output
      end
  end
end
