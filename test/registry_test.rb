require "test_helper"
require "rails_worktree/setup"
require "rails_worktree/registry"

class RegistryTest < Minitest::Test
  include RepositoryFixture

  def setup
    super
    @tree = RailsWorktree::GitWorktree.new(@linked)
    @main_tree = RailsWorktree::GitWorktree.new(@main)
    @config = RailsWorktree::Config.new(@main, "name" => "codetryout")
    @file = File.join(@tree.common_dir, "codetryout-worktrees.json")
    @registry = RailsWorktree::Registry.new(@main_tree, @config)
    @linked_registry = RailsWorktree::Registry.new(@tree, @config)
  end

  def test_registers_existing_checkouts_without_changing_previous_registrations
    other = "#{@linked} 2"
    git(@main, "worktree", "add", "--detach", other)
    entry = { "instance" => SecureRandom.uuid, "identity" => @tree.identity }
    File.write(@tree.git_path("codetryout-instance"), entry["instance"])
    File.write(@file, JSON.generate(@linked => entry))

    assert_empty @registry.run("prune")
    assert File.exist?("#{@file}.lock")
    assert_equal entry, entries.fetch(@linked)
    assert_equal [ @linked, other ], entries.keys.sort
    assert_equal File.read(RailsWorktree::GitWorktree.new(other).git_path("codetryout-instance")), entries[other]["instance"]
    before = entries
    git(@linked, "switch", "-c", "feature")
    @linked_registry.run("prepare") { flunk }
    assert_equal before, entries
  end

  def test_archive_preserves_server_and_roles_until_prune_confirms_removal
    @linked_registry.run("prepare")
    @linked_registry.record_setup("123456", %w[queue cable])
    original = entries.fetch(@linked)

    2.times do
      @linked_registry.run("archive") { |entry| assert_equal original, entry }
      @registry.run("prune") { flunk }
      assert_equal original, entries.fetch(@linked)
    end

    git(@main, "worktree", "remove", @linked)
    @registry.run("prune") { |entry| assert_equal original, entry }
    assert_empty entries
  end

  def test_requires_both_git_and_filesystem_removal
    @registry.run("prune")
    File.rename(@linked, "#{@linked}-away")
    _, warning = capture_io { @registry.run("prune") { flunk } }
    assert_includes warning, "Keeping"
    git(@main, "worktree", "prune", "--expire", "now")
    File.symlink("missing", @linked)
    capture_io { @registry.run("prune") { flunk } }
    File.unlink(@linked)
    removed = []
    2.times { @registry.run("prune") { |entry| removed << entry.fetch("identity") } }
    assert_equal [ @tree.identity ], removed
  end

  def test_replacement_can_only_be_reclaimed_by_its_own_setup
    @registry.run("prune")
    before = entries
    git(@main, "worktree", "remove", @linked)
    git(@main, "worktree", "add", "--detach", @linked)
    @registry.run("prune") { flunk }
    replacement = RailsWorktree::Registry.new(RailsWorktree::GitWorktree.new(@linked), @config)
    assert_raises(RailsWorktree::Error) { replacement.run("archive") { flunk } }
    assert_raises(RuntimeError) { replacement.run("prepare") { raise "busy" } }
    assert_equal before, entries
    removed = []
    2.times { replacement.run("prepare") { |entry| removed << entry.fetch("identity") } }
    assert_equal [ @tree.identity ], removed
    refute_equal before, entries
  end

  def test_missing_instance_on_configured_checkout_does_not_authorize_replacement
    @registry.run("prune")
    FileUtils.touch(@tree.git_path(RailsWorktree::Setup::MARKER))
    File.unlink(@tree.git_path("codetryout-instance"))
    assert_raises(RailsWorktree::Error) { @linked_registry.run("prepare") { flunk } }
  end

  def test_rejects_corrupt_registry_and_an_identity_with_only_the_correct_hash
    @registry.run("prune")
    copy = entries
    copy[@linked]["identity"].sub!(/\Afeature/, "wrong")
    git(@main, "worktree", "remove", @linked)
    [ JSON.generate(copy), "{", "[]" ].each do |bad|
      File.write(@file, bad)
      assert_raises(RailsWorktree::Error) { @registry.run("prune") { flunk } }
      assert_equal bad, File.read(@file)
    end
  end

  def test_incomplete_inventory_and_failed_git_abort_without_cleanup
    @registry.run("prune")
    before = entries
    def @main_tree.inventory = super.take(1)
    assert_raises(RailsWorktree::Error) { @registry.run("prune") { flunk } }
    File.unlink(File.join(@main, ".git/HEAD"))
    assert_raises(RailsWorktree::Error) { @registry.run("prune") { flunk } }
    assert_equal before, entries
  end

  def test_rechecks_after_discovery_and_protects_moved_checkouts
    @registry.run("prune")
    git(@main, "worktree", "remove", @linked)
    capture_io do
      assert_raises(RailsWorktree::Error) do
        @registry.run("prune") do |_, verify|
          git(@main, "worktree", "add", "--detach", @linked)
          verify.call
          flunk
        end
      end
    end
    assert entries.key?(@linked)
    @linked_registry.run("prepare") { }
    git(@main, "worktree", "move", @linked, "#{@linked}-moved")
    capture_io do
      assert_raises(RailsWorktree::Error) { @registry.run("prune") { flunk } }
    end
    assert entries.key?(@linked)
  end

  def test_setup_warns_for_an_unrelated_failure_and_concurrent_pruners_retry_once
    other = "#{@linked}-second"
    git(@main, "worktree", "add", "--detach", other)
    @registry.run("prune")
    git(@main, "worktree", "remove", other)
    _, warning = capture_io { @linked_registry.run("prepare") { raise "busy" } }
    assert_includes warning, "busy"
    assert entries.key?(other)
    capture_io do
      assert_raises(RailsWorktree::Error) { @registry.run("prune") { raise "busy" } }
    end
    removed = Queue.new
    threads = [ [ @registry, "prune" ], [ @linked_registry, "prepare" ] ].map do |registry, action|
      Thread.new { registry.run(action) { |entry| removed << entry.fetch("identity") } }
    end
    threads.each(&:value)
    assert_equal 1, removed.size
    assert_equal [ @linked ], entries.keys
  end

  private
    def entries = JSON.parse(File.read(@file))
end
