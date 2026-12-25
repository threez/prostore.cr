require "../../spec_helper"
require "../../../src/prostore/raft"
require "file_utils"

# Nodes in one process, which can be cut off from each other, stopped and
# started again.
class RaftCluster
  class Node
    getter id : String
    getter log : Raft::Log
    getter! conn : Prostore::Raft::Connection

    def initialize(@cluster : RaftCluster, @id, @dir : String)
      @log = Raft::Log::InMemory.new
    end

    def path : String
      "#{@dir}/#{@id}.db"
    end

    def start(peers = @cluster.ids - [@id], learners = [] of String) : Prostore::Raft::Connection
      @conn = conn = Prostore::Raft.open("sqlite3://#{path}?#{@cluster.params}", id: @id, peers: peers, learners: learners,
        transport: Raft::Transport::InMemory.new(@id), log: @log, config: @cluster.config,
        commit_timeout: @cluster.commit_timeout, lock_expiry: @cluster.lock_expiry)
      conn.start
      conn
    end

    def running? : Bool
      !@conn.nil?
    end

    def stop : Nil
      conn = @conn
      @conn = nil
      conn.try(&.close)
    end

    # Forgets the database but keeps the log, or the other way around.
    def delete_database : Nil
      Dir.glob("#{path}*") { |file| File.delete(file) }
    end

    def delete_log : Nil
      @log = Raft::Log::InMemory.new
    end

    def cut_off : Nil
      (@cluster.ids - [@id]).each { |other| Raft::Transport::InMemory.partition(@id, other) }
    end

    def reconnect : Nil
      (@cluster.ids - [@id]).each { |other| Raft::Transport::InMemory.heal(@id, other) }
    end

    # Models use the default connection.
    def use(& : Prostore::Raft::Connection -> T) : T forall T
      previous = Prostore.default_connection?
      Prostore.default_connection = conn
      begin
        yield conn
      ensure
        Prostore.default_connection = previous
      end
    end
  end

  getter nodes = [] of Node
  getter config : Raft::Config
  getter params : String
  getter commit_timeout : Time::Span
  getter lock_expiry : Time::Span

  def self.run(size = 3, **options, &)
    Raft::Transport::InMemory.reset
    dir = File.tempname("prostore-raft")
    Dir.mkdir(dir)
    cluster = new(size, dir, **options)
    begin
      cluster.nodes.each(&.start)
      cluster.nodes.each(&.conn.wait_until_ready)
      yield cluster
    ensure
      Raft::Transport::InMemory.heal_all
      cluster.nodes.each { |node| node.stop rescue nil }
      FileUtils.rm_rf(dir)
    end
  end

  def initialize(size : Int32, @dir : String, @params = "busy_timeout=5000", @commit_timeout = 5.seconds,
                 @lock_expiry = 2.seconds, snapshot_threshold = 1000)
    @config = Raft::Config.new(election_timeout_min: 100, election_timeout_max: 200, heartbeat_interval: 25,
      snapshot_threshold: snapshot_threshold)
    size.times { |i| @nodes << Node.new(self, "node-#{i + 1}", @dir) }
  end

  def ids : Array(String)
    @nodes.map(&.id)
  end

  def leader : Node
    RaftCluster.wait("a leader") { @nodes.any? { |node| node.running? && node.conn.node.role.leader? } }
    @nodes.select(&.running?).select(&.conn.node.role.leader?).max_by(&.conn.node.metrics.term)
  end

  def follower : Node
    current = leader
    @nodes.find! { |node| node.running? && node != current }
  end

  def self.wait(what : String, time = 10.seconds, & : -> Bool) : Nil
    deadline = Time.instant + time
    until yield
      raise "Timeout while waiting for #{what}" if Time.instant > deadline
      sleep 5.milliseconds
    end
  end

  # Waits until all running nodes have the same version, then compares the
  # contents of all tables.
  def should_be_equal : Nil
    running = @nodes.select(&.running?)
    running.each(&.conn.wait_until_ready)
    RaftCluster.wait("equal versions") { running.map(&.conn.version).uniq!.size == 1 }
    contents = running.map { |node| content(node.conn) }
    contents[1..].each(&.should(eq(contents.first)))
    running.each do |node|
      # With a new connection: others can report an index as damaged that another
      # connection has changed, until they search in it
      DB.open("sqlite3://#{node.path}", &.scalar("PRAGMA integrity_check")).should eq("ok")
      check_search_indexes(node.conn)
    end
  end

  private def content(conn) : Hash(String, Array(String))
    result = {} of String => Array(String)
    conn.query_each("SELECT name, coalesce(sql, '') FROM sqlite_master ORDER BY name") do |rs|
      result[rs.read(String)] = [rs.read(String)]
    end
    virtual = result.select { |_, rows| rows.first.starts_with?("CREATE VIRTUAL") }.keys
    result.each do |table, rows|
      next unless rows.first.starts_with?("CREATE TABLE")
      next if virtual.any? { |name| table.starts_with?(name + "_") }
      conn.query_each("SELECT * FROM \"#{table}\"") do |rs|
        rows << (0...rs.column_count).map { rs.read.inspect }.join("|")
      end
      rows.sort!
    end
    result
  end

  # The index of each node is its own, so it must match the rows.
  private def check_search_indexes(conn) : Nil
    names = [] of String
    conn.query_each("SELECT name FROM sqlite_master WHERE sql LIKE 'CREATE VIRTUAL TABLE%'") { |rs| names << rs.read(String) }
    conn.with_connection do |db|
      names.each do |name|
        # Goes around the replication, as it does not change anything
        code = LibSQLite3.exec(db.as(SQLite3::Connection), "INSERT INTO \"#{name}\"(\"#{name}\", rank) VALUES ('integrity-check', 1)", nil, nil, nil)
        raise "Search index #{name} differs from its table" unless code == 0
      end
    end
  end
end
