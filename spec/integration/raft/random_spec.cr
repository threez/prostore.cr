require "./spec_helper"

# Writers on all nodes, while nodes are cut off, stopped and started. What was
# confirmed must be there, once, and what was refused must not.
#
# `RAFT_SEED` repeats a run, `RAFT_ROUNDS` makes it longer.
describe "Prostore::Raft with random failures" do
  it "loses nothing and invents nothing" do
    seed = ENV["RAFT_SEED"]?.try(&.to_u64) || 42_u64
    rounds = ENV["RAFT_ROUNDS"]?.try(&.to_i) || 12
    random = Random.new(seed)

    RaftCluster.run(params: "busy_timeout=1500", commit_timeout: 1500.milliseconds, lock_expiry: 500.milliseconds,
      snapshot_threshold: 20) do |cluster|
      cluster.leader.conn.exec("CREATE TABLE log (id INTEGER PRIMARY KEY AUTOINCREMENT, entry TEXT NOT NULL)")
      cluster.leader.conn.exec("CREATE TABLE sum (id INTEGER PRIMARY KEY, value INTEGER NOT NULL)")
      cluster.leader.conn.exec("INSERT INTO sum VALUES (1, 0)")
      cluster.nodes.each(&.conn.wait_until_ready)

      confirmed = Set(String).new
      refused = Set(String).new
      unexpected = [] of Exception
      running = true
      finished = Channel(Nil).new
      writers = cluster.nodes.flat_map { |node| [{node, 1}, {node, 2}] }
      writers.each do |node, writer|
        spawn do
          number = 0
          while running
            conn = node.running? ? node.conn : nil
            next sleep(20.milliseconds) unless conn
            entry = "#{node.id}/#{writer}/#{number += 1}"
            begin
              conn.transaction(immediate: number.odd?) do |tx|
                tx.connection.exec("INSERT INTO log (entry) VALUES (?)", entry)
                sleep 1.millisecond if number % 5 == 0
                tx.connection.exec("UPDATE sum SET value = value + 1")
                if number % 7 == 0
                  refused << entry
                  raise DB::Rollback.new
                end
              end
              confirmed << entry unless number % 7 == 0
            rescue Prostore::Raft::Uncertain
              # may or may not be there
            rescue Prostore::Raft::Conflict | Prostore::Raft::Locked | Prostore::Raft::Unavailable
              refused << entry
              sleep 1.millisecond
            rescue ex : DB::Error | SQLite3::Exception | Channel::ClosedError
              # The node was stopped in the middle, or somebody else wrote first
              sleep 1.millisecond
              unexpected << ex if node.running? && node.conn.same?(conn) && !ex.message.to_s.includes?("locked")
            end
          end
        ensure
          finished.send(nil)
        end
      end

      rounds.times do
        node = cluster.nodes.sample(random)
        case random.rand(3)
        when 0
          node.cut_off
          sleep random.rand(100..700).milliseconds
          node.reconnect
        when 1
          node.stop
          sleep random.rand(20..400).milliseconds
          node.start
        else
          node.stop
          node.delete_database
          node.start
        end
        sleep random.rand(50..400).milliseconds
        cluster.nodes.each { |other| other.conn.node.error.try { |ex| raise ex } }
      end
      running = false
      writers.size.times { finished.receive }

      cluster.should_be_equal
      conn = cluster.nodes.first.conn
      entries = conn.db.query_all("SELECT entry FROM log", as: String)
      unexpected.map(&.inspect_with_backtrace).should be_empty
      entries.uniq.size.should eq(entries.size)
      (confirmed - entries.to_set).should be_empty
      (refused & entries.to_set).should be_empty
      conn.scalar("SELECT value FROM sum").should eq(entries.size)
      confirmed.should_not be_empty
    end
  end
end
