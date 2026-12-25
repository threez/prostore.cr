require "../prostore"
require "raft"
require "./raft/errors"
require "./raft/driver"

module Prostore
  # A SQLite database that is replicated to several nodes with
  # [raft.cr](https://github.com/threez/raft.cr), so that it survives the loss of
  # a minority of them. Each node has a complete copy, and all can read and write.
  #
  # Optional: add the shard `raft` to the application and
  # `require "prostore/raft"`.
  #
  # ```
  # conn = Prostore::Raft.open("sqlite3:///var/db/app.db",
  #   id: "node-1", peers: ["node-2", "node-3"],
  #   transport: Raft::Transport::TCP.new("0.0.0.0", 7001, addresses, cookie: secret),
  #   log: Raft::Log::File.new("/var/db/app-raft"))
  # conn.start
  # Prostore.default_connection = conn
  # Prostore.migrate(conn)
  # ```
  module Raft
    # Raft waits longer than by default before it elects another leader, because
    # SQLite can block a node for a while when it writes to the disk.
    def self.default_config : ::Raft::Config
      ::Raft::Config.new(election_timeout_min: 500, election_timeout_max: 1000, heartbeat_interval: 100)
    end

    # Opens the copy of this node. Call `Connection#start` to join the cluster.
    #
    # - *url*: a SQLite file, with the usual parameters. `busy_timeout` is how long
    #   a write waits for those of all nodes, 5 seconds by default
    # - *id*, *peers*, *transport*, *log*, *learners*: see `Raft::Node`
    # - *config*: timing of the elections and more, see `default_config`
    # - *commit_timeout*: how long a write waits for the confirmation of the majority
    # - *lock_expiry*: after which time the others stop waiting for a node that
    #   crashed while it was writing
    #
    # All nodes must start with an empty database, or with copies of the same file.
    def self.open(url : String, *, id : String, peers : Array(String), transport : ::Raft::Transport, log : ::Raft::Log,
                  config : ::Raft::Config = default_config, learners : Array(String) = [] of String,
                  commit_timeout : Time::Span = 10.seconds, lock_expiry : Time::Span = 10.seconds) : Connection
      raise Error.new("active_passive is not possible, as it can undo confirmed writes") if config.active_passive?
      url = Prostore::Connection.absolute_sqlite_url(url)
      uri = URI.parse(url)
      raise Error.new("Only SQLite can be replicated (sqlite3://)") unless uri.scheme == "sqlite3"
      options = SQLite3::Connection::Options.from_uri(uri)
      raise Error.new("An in-memory database cannot be replicated") if uri.opaque? || options.filename.empty? || options.filename.starts_with?(':')

      copy = Copy.new(options.filename, options)
      node = ::Raft::Node.new(id: id, peers: peers, state_machine: copy, transport: transport, log: log,
        config: config, learners: learners)
      lock_wait = options.busy_timeout.try(&.to_i?).try(&.milliseconds) || 5.seconds
      replica = Replica.new(node, copy, lock_wait, commit_timeout, lock_expiry)

      # Writers wait for the lock of the cluster. What is left are other processes.
      options = options.copy_with(busy_timeout: "250", journal_mode: "wal", synchronous: options.synchronous || "normal")
      driver = SQLite3::Driver.new
      params = HTTP::Params.parse(uri.query || "")
      connection_options = driver.connection_options(params)
      db = DB::Database.new(connection_options, driver.pool_options(params)) do
        ReplicatedConnection.new(connection_options, options, replica).as(DB::Connection)
      end
      adapter = ReplicatedAdapter.new(db)
      db.setup_connection { |conn| adapter.session_setup(conn) }
      Connection.new(db, adapter, url, replica)
    end

    # :nodoc:
    class ReplicatedAdapter < Adapter::SQLite::Adapter
      def introspect_table_names(executor : Executor = @db) : Array(String)
        super.reject(STATE_TABLE)
      end
    end

    # The connection of a node, see `Raft.open`. It can do everything that
    # `Prostore::Connection` can.
    #
    # Reads use the copy of this node. A write returns once a majority of the
    # nodes has it, and can raise `Locked`, `Unavailable`, `Conflict` and
    # `Uncertain`.
    class Connection < Prostore::Connection
      # :nodoc:
      def initialize(db : DB::Database, adapter : Adapter::Base, url : String, @replica : Replica)
        super(db, adapter, url)
      end

      # For metrics, membership and `Raft::PrometheusCollector`.
      def node : ::Raft::Node
        @replica.node
      end

      # The number of transactions that the copy of this node has.
      def version : UInt64
        @replica.copy.version
      end

      # Joins the cluster. Returns at once, see `#wait_until_ready`.
      def start : Nil
        @replica.start
      end

      # Waits until there is a leader and this node has all confirmed writes.
      # Raises `Unavailable` after *timeout*.
      def wait_until_ready(timeout : Time::Span = 30.seconds) : Nil
        catch_up(timeout)
      end

      # Reads in the block see every write that any node has confirmed before.
      # Without it, a read can miss the latest writes of other nodes.
      #
      # Raises `Unavailable` if there is no contact to the leader.
      def consistent(timeout : Time::Span = 5.seconds, &)
        catch_up(timeout)
        yield
      end

      private def catch_up(time : Time::Span) : Nil
        deadline = Time.instant + time
        version = @replica.latest_version(time)
        return if @replica.copy.wait_for(version, {deadline - Time.instant, Time::Span.zero}.max)
        raise Unavailable.new("This node does not receive the changes of the others")
      end

      # Leaves the cluster and closes the database. The node can come back with the
      # same database and log.
      def close : Nil
        @replica.stop
      ensure
        begin
          super
        ensure
          @replica.copy.close
        end
      end
    end
  end
end
