require "digest/sha256"
require "./command"

module Prostore
  module Raft
    # :nodoc:
    # The database file of this node, as the state machine of raft.
    #
    # `apply`, `snapshot` and `restore` run on the event loop of raft, so they must
    # not wait for anything. In particular, a transaction of this node that is in
    # the way is rolled back.
    class Copy < ::Raft::StateMachine
      # Answers to a proposed command.
      APPLIED = Bytes[1]
      SKIPPED = Bytes[0]

      # A transaction of this node that waits for its command to come back.
      class Pending
        # `nil` if the transaction had to be rolled back in the meantime. Its command
        # can still come back, and is then applied like that of another node.
        property connection : ReplicatedConnection?
        # Receives whether the transaction was committed. Closed if that is unknown,
        # because this node has failed.
        getter result = Channel(Bool).new(1)

        def initialize(@connection)
        end
      end

      @version = 0_u64
      @lineage = 0_u64
      # The version including the commands of the open batch.
      @next_version = 0_u64

      def initialize(path : String, pragmas : SQLite3::Connection::Options)
        options = pragmas.copy_with(filename: path, journal_mode: "wal", foreign_keys: "off",
          busy_timeout: "5000", synchronous: pragmas.synchronous || "normal")
        @db = SQLite3::Connection.new(DB::Connection::Options.new, options)
        @mutex = Mutex.new
        @pending = {} of UInt64 => Pending
        @writers = Set(ReplicatedConnection).new
        @waiting = [] of {UInt64, Channel(Nil)}
        @batch = false
        SQLite.execute(@db, "CREATE TABLE IF NOT EXISTS #{STATE_TABLE} " \
                            "(id INTEGER PRIMARY KEY CHECK (id = 1), version INTEGER NOT NULL, lineage INTEGER NOT NULL)")
        SQLite.execute(@db, "INSERT OR IGNORE INTO #{STATE_TABLE} VALUES (1, 0, 0)")
        load_state
      end

      def close : Nil
        @db.close
      end

      # The number of transactions that are part of this copy.
      def version : UInt64
        @mutex.synchronize { @version }
      end

      # The history this copy belongs to, or 0 if it has none yet.
      def lineage : UInt64
        @mutex.synchronize { @lineage }
      end

      # Waits until the copy has at least *version*.
      def wait_for(version : UInt64, time : Time::Span) : Bool
        reached = Channel(Nil).new(1)
        @mutex.synchronize do
          return true if @version >= version
          @waiting << {version, reached}
        end
        select
        when reached.receive
          true
        when timeout(time)
          @mutex.synchronize { @waiting.reject! { |_, channel| channel.same?(reached) } }
          false
        end
      end

      # A fingerprint of the content before the first command. All nodes must
      # start with the same, normally an empty database.
      def origin : String
        digest = Digest::SHA256.new
        tables = [] of String
        @db.query_each("SELECT type, name, sql FROM sqlite_master WHERE name <> ? ORDER BY type, name", STATE_TABLE) do |rs|
          type, name, sql = rs.read(String, String, String?)
          digest << type << "\0" << name << "\0" << (sql || "") << "\0"
          tables << name if type == "table"
        end
        tables.each do |table|
          digest << @db.scalar("SELECT COUNT(*) FROM #{Adapter::SQLite::DDL.quote_ident(table)}").to_s << "\0"
        end
        digest.hexfinal
      end

      # ---- transactions of this node -------------------------------------------

      # *connection* is going to write. A transaction that has lost the lock to it
      # may still be open.
      def writing(connection : ReplicatedConnection) : Nil
        abort_writers(except: connection)
        @mutex.synchronize { @writers << connection }
      end

      def not_writing(connection : ReplicatedConnection) : Nil
        @mutex.synchronize { @writers.delete(connection) }
      end

      def expect(command : Command, connection : ReplicatedConnection) : Pending
        pending = Pending.new(connection)
        @mutex.synchronize { @pending[command.id] = pending }
        pending
      end

      # Returns `false` if the result is known, or about to be.
      def withdraw(command : Command) : Bool
        !take_pending(command.id).nil?
      end

      private def take_pending(id : UInt64) : Pending?
        @mutex.synchronize { @pending.delete(id) }
      end

      private def abort_writers(except : ReplicatedConnection? = nil) : Nil
        writers = @mutex.synchronize do
          found = @writers.reject(&.same?(except))
          @writers.subtract(found)
          @pending.each_value { |pending| pending.connection = nil if found.includes?(pending.connection) }
          found
        end
        writers.each(&.abort)
      end

      # The version they are based on is outdated, so all nodes will skip them.
      private def reject_pending : Nil
        rejected = @mutex.synchronize do
          values = @pending.values
          @pending.clear
          values
        end
        rejected.each(&.result.send(false))
      end

      # ---- state machine -------------------------------------------------------

      # Empty commands come from `Raft::Node#read`.
      def apply(command : Bytes) : Bytes
        apply([command]).first
      end

      def apply(commands : Array(Bytes)) : Array(Bytes)
        results = commands.map { |data| data.empty? ? Bytes.empty : apply_command(Command.from_slice(data)) }
        commit_batch
        results
      rescue ex
        if @batch
          @batch = false
          SQLite.execute(@db, "ROLLBACK") if SQLite.in_transaction?(@db)
        end
        raise ex
      end

      private def apply_command(command : Command) : Bytes
        check_lineage(command)
        return SKIPPED if command.base < @next_version
        if command.base > @next_version
          raise Diverged.new("This copy of the database has version #{@next_version}, but the next change is based on " \
                             "version #{command.base}. Replace the database of " \
                             "this node with a backup of another one, and delete its raft log")
        end

        @lineage = command.lineage
        pending = take_pending(command.id)
        if connection = pending.try(&.connection)
          commit_batch
          @next_version += 1
          connection.commit_applied(state_sql)
          not_writing(connection)
          publish
        else
          apply_foreign(command)
          commit_batch if pending
        end
        pending.try(&.result.send(true))
        reject_pending
        APPLIED
      rescue ex
        pending.try(&.result.close)
        raise ex
      end

      # The first command decides on the history. Several nodes may have tried to
      # send one, so others with base 0 are just late.
      private def check_lineage(command : Command) : Nil
        if @next_version == 0
          own = @mutex.synchronize { @pending.has_key?(command.id) }
          return if own || command.base > 0
          return if command.origin == origin
          raise Diverged.new("This node started with a different database than the others. " \
                             "Start all nodes with an empty database, or with copies of the same file")
        elsif command.base > 0 && command.lineage != @lineage
          raise Diverged.new("This copy of the database belongs to another cluster")
        end
      end

      private def apply_foreign(command : Command) : Nil
        abort_writers
        if command.foreign_keys?
          # Has no effect in a transaction
          commit_batch
          SQLite.execute(@db, "PRAGMA foreign_keys = ON")
        end
        unless @batch
          SQLite.execute(@db, "BEGIN IMMEDIATE")
          @batch = true
        end
        command.segments.each do |segment|
          case segment
          in Bytes              then SQLite.apply(@db, segment)
          in Command::Statement then run(segment)
          end
        end
        command.sequences.try { |sequences| replace_sequences(sequences) if sequences? || !sequences.empty? }
        @next_version += 1
        commit_batch if command.foreign_keys?
      ensure
        SQLite.execute(@db, "PRAGMA foreign_keys = OFF") if command.foreign_keys?
      end

      private def run(segment : Command::Statement) : Nil
        statement = @db.build_prepared_statement(segment.sql)
        begin
          statement.exec(args: segment.args)
        ensure
          statement.close
        end
      rescue ex : SQLite3::Exception
        raise Diverged.new("Cannot repeat a statement of another node: #{ex.message} (#{segment.sql})", cause: ex)
      end

      # SQLite creates the table with the first AUTOINCREMENT.
      private def sequences? : Bool
        SQLite.scalar(@db, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'sqlite_sequence'") > 0
      end

      private def replace_sequences(sequences : Array({String, Int64})) : Nil
        @db.exec("DELETE FROM sqlite_sequence")
        sequences.each { |name, value| @db.exec("INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?)", name, value) }
      end

      private def commit_batch : Nil
        return unless @batch
        SQLite.execute(@db, state_sql)
        SQLite.execute(@db, "COMMIT")
        @batch = false
        publish
      end

      private def state_sql : String
        "UPDATE #{STATE_TABLE} SET version = #{@next_version}, lineage = #{@lineage.to_i64!}"
      end

      private def publish : Nil
        @mutex.synchronize do
          @version = @next_version
          @waiting.reject! do |version, reached|
            reached.send(nil) if version <= @version
            version <= @version
          end
        end
      end

      def snapshot : Bytes
        SQLite.dump(@db)
      end

      # Called with a snapshot of the leader, and with the own one after a
      # restart. The database is normally newer than the latter.
      def restore(io : IO) : Nil
        SQLite.with_image(io.getb_to_end) do |image|
          version, lineage = SQLite.state(image)
          same = lineage == @lineage || @next_version == 0
          raise Diverged.new("This copy of the database belongs to another cluster") unless same || version == 0
          next if version <= @next_version
          # It is not known whether the pending commands are part of the snapshot
          abort_writers
          image.dump(@db)
          load_state
          publish
        end
      end

      private def load_state : Nil
        @next_version, @lineage = SQLite.state(@db)
        @version = @next_version
      end
    end
  end
end
