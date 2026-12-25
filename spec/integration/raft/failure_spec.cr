require "./spec_helper"

private def with_table(size = 3, **options, &)
  RaftCluster.run(size, **options) do |cluster|
    cluster.leader.conn.exec("CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT)")
    cluster.nodes.each(&.conn.wait_until_ready)
    yield cluster
  end
end

private def add(node, text) : Nil
  node.conn.exec("INSERT INTO t (x) VALUES (?)", text)
end

private def count(node) : Int64
  node.conn.scalar("SELECT COUNT(*) FROM t").as(Int64)
end

describe "Prostore::Raft when something fails" do
  it "goes on writing when the leader is lost" do
    with_table do |cluster|
      add(cluster.follower, "before")
      old = cluster.leader
      old.stop
      cluster.nodes.select(&.running?).each { |node| add(node, "after #{node.id}") }
      old.start
      add(old, "back")
      cluster.should_be_equal
      count(old).should eq(4)
    end
  end

  it "commits an open transaction with the next leader" do
    with_table do |cluster|
      node = cluster.follower
      node.conn.transaction(immediate: true) do |tx|
        tx.connection.exec("INSERT INTO t (x) VALUES ('survives')")
        cluster.leader.stop
      end
      count(node).should eq(1)
      cluster.nodes.find! { |other| !other.running? }.start
      cluster.should_be_equal
    end
  end

  it "reads but does not write without the majority" do
    with_table(params: "busy_timeout=300", commit_timeout: 500.milliseconds) do |cluster|
      add(cluster.follower, "a")
      cluster.nodes.each(&.conn.wait_until_ready)
      alone = cluster.follower
      alone.cut_off
      RaftCluster.wait("the loss of the leader") { alone.conn.node.leader_id.nil? || true }
      expect_raises(Prostore::Raft::Unavailable) { add(alone, "no") }
      count(alone).should eq(1)
      expect_raises(Prostore::Raft::Unavailable) { alone.conn.consistent(300.milliseconds) { count(alone) } }
      add(cluster.nodes.find! { |node| node != alone }, "b")
      alone.reconnect
      cluster.should_be_equal
      count(alone).should eq(2)
    end
  end

  it "does not confirm a write of a leader that lost the others" do
    with_table(commit_timeout: 600.milliseconds) do |cluster|
      old = cluster.leader
      error = expect_raises(Prostore::Raft::Error) do
        old.conn.transaction(immediate: true) do |tx|
          tx.connection.exec("INSERT INTO t (x) VALUES ('lost')")
          old.cut_off
        end
      end
      error.should be_a(Prostore::Raft::Uncertain)
      others = cluster.nodes.reject(old)
      RaftCluster.wait("a new leader") { others.any?(&.conn.node.role.leader?) }
      add(others.first, "new")
      old.reconnect
      add(old, "again")
      cluster.should_be_equal
      old.conn.db.query_all("SELECT x FROM t ORDER BY id", as: String).should eq(["new", "again"])
    end
  end

  it "ends a transaction that lost its lock to another node" do
    with_table(lock_expiry: 300.milliseconds) do |cluster|
      slow = cluster.follower
      other = cluster.nodes.find! { |node| node != slow && node != cluster.leader }
      error = expect_raises(Prostore::Raft::Conflict) do
        slow.conn.transaction(immediate: true) do |tx|
          tx.connection.exec("INSERT INTO t (x) VALUES ('slow')")
          slow.cut_off
          add(other, "faster")
          slow.reconnect
          RaftCluster.wait("the write of the other node") { slow.conn.version == other.conn.version }
          tx.connection.exec("INSERT INTO t (x) VALUES ('too late')")
        end
      end
      error.message.to_s.should contain("rolled back")
      add(slow, "retry")
      cluster.should_be_equal
      slow.conn.db.query_all("SELECT x FROM t ORDER BY id", as: String).should eq(["faster", "retry"])
    end
  end

  it "keeps the lock during a long transaction" do
    with_table(lock_expiry: 300.milliseconds) do |cluster|
      slow, fast = cluster.nodes.reject(cluster.leader)
      written = Channel(Nil).new
      slow.conn.transaction(immediate: true) do |tx|
        spawn { add(fast, "second"); written.send(nil) }
        sleep 900.milliseconds
        tx.connection.exec("INSERT INTO t (x) VALUES ('first')")
      end
      written.receive
      cluster.should_be_equal
      slow.conn.db.query_all("SELECT x FROM t ORDER BY id", as: String).should eq(["first", "second"])
    end
  end

  it "passes the lock on when its owner is gone" do
    with_table(lock_expiry: 300.milliseconds) do |cluster|
      owner, other = cluster.nodes.reject(cluster.leader)
      begin
        owner.conn.transaction(immediate: true) { owner.stop }
      rescue
      end
      add(other, "goes on")
      count(other).should eq(1)
    end
  end

  it "gives up waiting for the lock after the busy_timeout" do
    with_table(params: "busy_timeout=200") do |cluster|
      one, two = cluster.nodes
      one.conn.transaction(immediate: true) do
        expect_raises(Prostore::Raft::Locked, "database is locked") { add(two, "no") }
      end
      add(two, "yes")
      cluster.should_be_equal
    end
  end

  it "catches up after a restart, with whatever is left" do
    with_table(snapshot_threshold: 10) do |cluster|
      node = cluster.follower
      5.times { |i| add(node, i.to_s) }
      image = File.tempname("old", ".db")
      node.stop
      File.copy(node.path, image)
      node.start
      5.times { |i| add(node, i.to_s) }
      node.stop

      # The database lost its last transactions, which the log still has
      node.delete_database
      File.rename(image, node.path)
      node.start
      node.conn.wait_until_ready
      count(node).should eq(10)

      25.times { |i| add(cluster.leader, i.to_s) }
      node.stop
      # Without the database, and then without anything
      node.delete_database
      node.start
      cluster.should_be_equal
      node.stop
      node.delete_database
      node.delete_log
      node.start
      cluster.should_be_equal
      count(node).should eq(35)
      node.conn.node.metrics.snapshots_installed.should be > 0
      add(node, "works")
      cluster.should_be_equal
    end
  end

  it "installs a snapshot while connections are open" do
    with_table(snapshot_threshold: 5) do |cluster|
      node = cluster.follower
      count(node).should eq(0)
      node.cut_off
      60.times { |i| add(cluster.leader, i.to_s) }
      cluster.leader.conn.exec("ALTER TABLE t ADD COLUMN extra TEXT")
      node.reconnect
      node.conn.wait_until_ready
      node.conn.node.metrics.snapshots_installed.should be > 0
      count(node).should eq(60)
      node.conn.exec("INSERT INTO t (x, extra) VALUES ('a', 'b')")
      cluster.should_be_equal
    end
  end

  it "adds a node to a running cluster" do
    with_table(snapshot_threshold: 5) do |cluster|
      12.times { |i| add(cluster.follower, i.to_s) }
      extra = RaftCluster::Node.new(cluster, "node-4", File.dirname(cluster.nodes[0].path))
      extra.start(cluster.ids, learners: ["node-4"])
      cluster.leader.conn.node.add_learner("node-4")
      extra.conn.wait_until_ready
      cluster.leader.conn.node.promote_learner("node-4")
      add(extra, "hello")
      cluster.nodes << extra
      cluster.should_be_equal
    end
  end

  it "stops a node whose database differs" do
    with_table do |cluster|
      node = cluster.follower
      node.stop
      DB.open("sqlite3://#{node.path}", &.exec("INSERT INTO t (id, x) VALUES (1, 'behind the back')"))
      node.start
      add(cluster.leader, "regular")
      RaftCluster.wait("the node to stop") { !node.conn.node.running? }
      node.conn.node.error.should be_a(Prostore::Raft::Diverged)
      expect_raises(Prostore::Raft::Unavailable, "this copy of the database differs") { add(node, "x") }
    end
  end

  it "stops a node that started with another database" do
    RaftCluster.run do |cluster|
      node = cluster.follower
      node.stop
      DB.open("sqlite3://#{node.path}", &.exec("CREATE TABLE own (id INTEGER PRIMARY KEY)"))
      node.start
      cluster.leader.conn.exec("CREATE TABLE t (id INTEGER PRIMARY KEY)")
      RaftCluster.wait("the node to stop") { !node.conn.node.running? }
      node.conn.node.error.to_s.should contain("different database")
    end
  end

  it "starts with copies of an existing database" do
    RaftCluster.run do |cluster|
      cluster.nodes.each(&.stop)
      cluster.nodes.each do |node|
        node.delete_database
        node.delete_log
        DB.open("sqlite3://#{node.path}") do |db|
          db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, x TEXT)")
          db.exec("INSERT INTO t VALUES (1, 'old')")
        end
      end
      cluster.nodes.each(&.start)
      add(cluster.follower, "new")
      cluster.should_be_equal
      count(cluster.leader).should eq(2)
    end
  end

  it "refuses configurations that cannot work" do
    options = {id: "a", peers: [] of String, transport: Raft::Transport::InMemory.new("a"), log: Raft::Log::InMemory.new}
    expect_raises(Prostore::Raft::Error, "in-memory") { Prostore::Raft.open("sqlite3::memory:", **options) }
    expect_raises(Prostore::Raft::Error, "Only SQLite") { Prostore::Raft.open("postgres://localhost/x", **options) }
    expect_raises(Prostore::Raft::Error, "active_passive") do
      Prostore::Raft.open("sqlite3:///tmp/x.db", **options, config: Raft::Config.new(active_passive: true))
    end
  end
end
