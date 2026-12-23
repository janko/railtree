require "test_helper"
require "railtree/database_cloner"

class DatabaseDisconnectTest < Minitest::Test
  class Cloner < Railtree::DatabaseCloner
    attr_reader :delays

    def initialize(*observations)
      @observations = observations
      @delays = []
    end

    def verify
      verify_temporary!(nil, "example_copy", 42)
    end

    private
      def sleep(seconds)
        @delays << seconds
      end

      def database(connection, name)
        @observations.length > 1 ? @observations.shift : @observations.first
      end
  end

  BUSY = { "oid" => 42, "sessions" => 1 }.freeze
  READY = { "oid" => 42, "sessions" => 0 }.freeze

  def test_a_disconnecting_backend_can_finish
    cloner = Cloner.new(BUSY, BUSY, READY)
    cloner.verify
    assert_equal [0.025, 0.025], cloner.delays
  end

  def test_a_persistent_session_blocks_publication
    cloner = Cloner.new(BUSY)
    assert_raises(Railtree::Error) { cloner.verify }
    assert_equal 20, cloner.delays.length
  end

  def test_a_missing_or_replaced_database_stops_the_wait
    [nil, READY.merge("oid" => 43)].each do |changed|
      cloner = Cloner.new(BUSY, changed, READY)
      assert_raises(Railtree::Error) { cloner.verify }
      assert_equal 1, cloner.delays.length
    end
  end
end
