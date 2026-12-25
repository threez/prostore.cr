require "./replica"

module Prostore
  module Raft
    # :nodoc:
    # What SQLite reported about a statement when it was prepared.
    # *column* is only set for an UPDATE, *old_rows* also for a DELETE.
    record Write, table : String, database : String, trigger : String?, column : String?, old_rows : Bool

    # :nodoc:
    # A SQLite connection whose transactions are committed by the whole cluster.
    #
    # Everything that goes through crystal-db ends up here: models, migrations and
    # SQL of the application. Reading statements are passed on as they are.
    class ReplicatedConnection < SQLite3::Connection
      SQLITE_DELETE =  9
      SQLITE_INSERT = 18
      SQLITE_UPDATE = 23
      SQLITE_OK     =  0
      # For DELETE this means: go through the rows one by one. Otherwise SQLite
      # empties a table without telling the session.
      SQLITE_IGNORE = 2

      # The names of tables that need special treatment.
      private record Catalog, schema_version : Int64, virtual : Set(String), without_key : Set(String),
        uncertain : Set({String, String}), uncertain_parents : Set(String) do
        SHADOW_SUFFIXES = %w[_data _idx _content _docsize _config]

        # The tables in which FTS5 stores an index. Every node maintains its own.
        def shadow?(table : String) : Bool
          SHADOW_SUFFIXES.any? { |suffix| table.ends_with?(suffix) && virtual.includes?(table.rchop(suffix)) }
        end
      end

      @collected : Array(Write)?
      @defining = false
      @token : UInt64?
      @session : ChangeRecorder?
      @catalog : Catalog?
      @aborted = false
      # SQLite must not be called anymore.
      @gone = false
      @foreign_keys = false

      def initialize(options : DB::Connection::Options, sqlite_options : SQLite3::Connection::Options, @replica : Replica)
        @segments = [] of Command::Segment
        @sequences = [] of {String, Int64}
        @savepoints = [] of {String, Int32}
        # The event loop of raft can end the transaction, from another thread if
        # there are several
        @guard = Mutex.new(:reentrant)
        super(options, sqlite_options)
        # Without it, INSERT OR REPLACE skips the triggers of the search index
        SQLite.execute(self, "PRAGMA recursive_triggers = ON")
        SQLite.check self, LibSQLite3.prostore_raft_authorizer(self,
          ->(context : Void*, action : Int32, table : UInt8*, column : UInt8*, database : UInt8*, trigger : UInt8*) {
            context.as(ReplicatedConnection).authorize(action, table, column, database, trigger)
          }, self.as(Void*))
      end

      protected def authorize(action : Int32, table : UInt8*, column : UInt8*, database : UInt8*, trigger : UInt8*) : Int32
        return SQLITE_OK unless action.in?(SQLITE_DELETE, SQLITE_INSERT, SQLITE_UPDATE)
        if collected = @collected
          collected << Write.new(String.new(table), database.null? ? "" : String.new(database),
            trigger.null? ? nil : String.new(trigger),
            column.null? || action != SQLITE_UPDATE ? nil : String.new(column), action != SQLITE_INSERT)
        end
        action == SQLITE_DELETE && !@defining ? SQLITE_IGNORE : SQLITE_OK
      end

      def build_prepared_statement(query) : ReplicatedStatement
        kind = ReplicatedStatement::Kind.of(query)
        @collected = collected = [] of Write
        @defining = kind.definition?
        statement = ReplicatedStatement.new(self, query, kind)
        statement.writes = collected.uniq
        statement
      ensure
        @collected = nil
        @defining = false
      end

      protected def do_close
        rollback_transaction
        @gone = true
        begin
          super
        rescue ex : SQLite3::Exception
          # Something still uses a statement. SQLite closes the file after that.
          LibSQLite3.close_v2(self)
          Replica::LOGGER.debug(exception: ex) { "A connection was closed while it was in use" }
        end
      end

      # crystal-db would consider the transaction open after a failed start.
      def perform_begin_transaction
        super
      rescue ex
        release_from_transaction
        raise ex
      end

      # The same after a failed commit. SQLite also keeps it open if there are unresolved foreign keys.
      def perform_commit_transaction
        super
      rescue ex
        rollback_transaction
        release_from_transaction
        raise ex
      end

      # ---- transactions ----------------------------------------------------------

      def begin_immediate(& : -> T) : T forall T
        raise SQLite3::Exception.new(self) if already_in_transaction?
        lock
        begin
          result = yield
          start_recording
          result
        rescue ex
          rollback_transaction
          raise ex
        end
      end

      # SQLite has the right error message for this.
      private def already_in_transaction? : Bool
        return false unless SQLite.in_transaction?(self)
        LibSQLite3.exec(self, "BEGIN", nil, nil, nil) != 0
      end

      def commit(& : -> T) : T forall T
        raise_if_aborted
        return yield if @token.nil?
        commit_transaction
        # Has nothing to do anymore, but the caller expects a result
        SQLite.execute(self, "BEGIN")
        yield
      end

      def rollback(& : -> T) : T forall T
        @aborted = false
        raise_if_aborted
        # The transaction may be over already, after a failed commit
        SQLite.execute(self, "BEGIN") unless SQLite.in_transaction?(self)
        result = yield
        stop_writing
        result
      end

      def savepoint(name : String, & : -> T) : T forall T
        raise_if_aborted
        unless SQLite.in_transaction?(self)
          raise Unsupported.new("A savepoint needs a transaction around it in a replicated database")
        end
        result = yield
        # Changes from before and after must stay apart
        finish_segment
        @savepoints << {name, @segments.size}
        record_rows if @token
        result
      end

      def rollback_to(name : String, & : -> T) : T forall T
        raise_if_aborted
        result = yield
        if index = @savepoints.rindex { |savepoint, _| savepoint == name }
          @savepoints.truncate(0, index + 1)
          @session.try(&.close)
          @session = nil
          @segments.truncate(0, @savepoints.last[1])
          record_rows if @token
        end
        result
      end

      def release_savepoint(name : String, & : -> T) : T forall T
        raise_if_aborted
        result = yield
        if index = @savepoints.rindex { |savepoint, _| savepoint == name }
          @savepoints.truncate(0, index)
        end
        result
      end

      # Runs a writing statement, in a transaction of its own if there is none.
      def write(statement : ReplicatedStatement, args : Enumerable, & : -> T) : T forall T
        raise_if_aborted
        if SQLite.in_transaction?(self)
          unless @token
            lock
            start_recording
          end
          return record(statement, args) { yield }
        end

        begin_single_write
        begin
          result = record(statement, args) { yield }
        rescue ex
          rollback_transaction
          raise ex
        end
        commit_transaction
        result
      end

      # Like `write`, for a statement that returns rows. The transaction ends when
      # the rows are closed. Returns whether it is one of its own.
      def write_with_rows(statement : ReplicatedStatement, args : Enumerable, & : -> T) : {T, Bool} forall T
        single = !SQLite.in_transaction?(self)
        raise_if_aborted
        begin_single_write if single
        unless @token
          lock
          start_recording
        end
        {record(statement, args) { yield }, single}
      rescue ex
        rollback_transaction if single
        raise ex
      end

      def finish_single_write(failed : Bool) : Nil
        failed ? rollback_transaction : commit_transaction
      end

      private def begin_single_write : Nil
        lock
        SQLite.execute(self, "BEGIN IMMEDIATE")
        start_recording
      rescue ex
        rollback_transaction
        raise ex
      end

      def raise_if_aborted : Nil
        raise Unavailable.new("The connection to the database is closed") if @gone
        return unless @aborted
        raise Conflict.new("Another node wrote in the meantime. The transaction was rolled back and can be repeated")
      end

      private def lock : Nil
        @token = @replica.acquire
        raise_if_aborted
        @replica.copy.writing(self)
      end

      # Ends the lock, whatever became of the transaction.
      private def stop_writing : Nil
        @session.try(&.close)
        @session = nil
        @segments.clear
        @savepoints.clear
        @foreign_keys = false
        if token = @token
          @token = nil
          @replica.copy.not_writing(self)
          @replica.release(token)
        end
      end

      private def rollback_transaction : Nil
        @guard.synchronize do
          @session.try(&.close)
          @session = nil
          SQLite.execute(self, "ROLLBACK") if !@gone && SQLite.in_transaction?(self)
        end
      ensure
        @aborted = false
        stop_writing
      end

      # Called by the copy, on the event loop of raft, when it has to apply the
      # changes of another node.
      def abort : Nil
        @guard.synchronize do
          @session.try(&.close)
          @session = nil
          return if @gone || !SQLite.in_transaction?(self)
          SQLite.execute(self, "ROLLBACK")
          @aborted = true
        end
      end

      # Called by the copy, on the event loop of raft, when the command of the open
      # transaction has come back.
      def commit_applied(state_sql : String) : Nil
        SQLite.execute(self, state_sql)
        SQLite.execute(self, "COMMIT")
      end

      private def commit_transaction : Nil
        finish_segment
        sequences = read_sequences
        if @segments.empty? && sequences == @sequences || SQLite.deferred_violations?(self)
          # Fails if there are unresolved foreign keys. That must happen before the
          # other nodes get the changes.
          SQLite.execute(self, "COMMIT")
        else
          # A rebuilt table can end up with the same counter here, but without
          # one where the statements are repeated.
          changed = sequences != @sequences || @segments.any?(Command::Statement)
          @replica.commit(self, build_command(changed ? sequences : nil))
          @token = nil # the leader has taken the lock back
          # It may have been rolled back here, and then come back like the transaction
          # of another node
          @aborted = false
        end
        stop_writing
      rescue ex
        rollback_transaction
        raise ex
      end

      private def build_command(sequences : Array({String, Int64})?) : Command
        copy = @replica.copy
        # Of the state that this transaction sees
        base, lineage = SQLite.state(self)
        first = base == 0
        Command.new(@token.as(UInt64), first ? Random::Secure.rand(UInt64) : lineage, base,
          @segments.dup, sequences, @foreign_keys, first ? copy.origin : "")
      end

      # ---- recording -------------------------------------------------------------

      private def start_recording : Nil
        @segments.clear
        @sequences = read_sequences
        record_rows
      end

      private def record_rows : Nil
        tables = catalog
        @session = ChangeRecorder.new(self) { |table| table != STATE_TABLE && !tables.shadow?(table) }
      end

      private def finish_segment : Nil
        return unless session = @session
        @session = nil
        begin
          changes = session.changes
          @segments << changes unless changes.empty?
        ensure
          session.close
        end
      end

      private def record(statement : ReplicatedStatement, args : Enumerable, & : -> T) : T forall T
        refresh(statement)
        check_supported(statement)
        @guard.synchronize do
          raise_if_aborted
          return yield unless repeated?(statement)

          finish_segment
          @defining = statement.kind.definition?
          begin
            before = catalog.schema_version
            result = yield
            # Such as `CREATE TABLE IF NOT EXISTS` for an existing table
            return result if statement.kind.schema? && catalog.schema_version == before
            @segments << Command::Statement.new(statement.command, args.map { |arg| encode(arg) }.to_a.map(&.as(Command::Value)))
            @foreign_keys ||= SQLite.scalar(self, "PRAGMA foreign_keys") == 1
            result
          ensure
            @defining = false
            record_rows if SQLite.in_transaction?(self)
          end
        end
      end

      # Whether the other nodes run the statement, instead of getting its rows.
      private def repeated?(statement : ReplicatedStatement) : Bool
        statement.kind.definition? || statement.writes.any? { |write| write.trigger.nil? && catalog.virtual.includes?(write.table) }
      end

      # SQLite prepares a statement again when the schema has changed. It may then
      # write to other tables, e.g. because there is a new trigger.
      private def refresh(statement : ReplicatedStatement) : Nil
        version = catalog.schema_version
        return if statement.schema_version == version
        if statement.schema_version || statement.writes.empty?
          current = build_prepared_statement(statement.command)
          statement.writes = current.writes
          current.close
        end
        statement.schema_version = version
      end

      private def check_supported(statement : ReplicatedStatement) : Nil
        return if statement.kind.definition?
        statement.writes.each do |write|
          next unless write.database == "main"
          next if catalog.virtual.includes?(write.table)
          if trigger = write.trigger
            raise Unsupported.new("The trigger `#{trigger}` writes to `#{write.table}`. It would run on every node, so " \
                                  "a replicated database only allows triggers that maintain a full-text index")
          end
          next if write.table == "sqlite_sequence"
          if write.table == STATE_TABLE || catalog.without_key.includes?(write.table)
            raise Unsupported.new("Cannot replicate changes of `#{write.table}`: it needs a primary key that cannot be NULL")
          end
          check_defaults(statement, write)
        end
      end

      # See `SQLite.loses_defaults?`
      private def check_defaults(statement : ReplicatedStatement, write : Write) : Nil
        return if catalog.uncertain.empty?
        affected = if column = write.column
                     catalog.uncertain.includes?({write.table, column})
                   elsif statement.command.matches?(/\bREPLACE\s+INTO\b|\bOR\s+REPLACE\b/i)
                     catalog.uncertain.any? { |table, _| table == write.table }
                   end
        return unless affected || (write.old_rows && catalog.uncertain_parents.includes?(write.table))
        raise Unsupported.new("Cannot replicate this change of `#{write.table}`: it can set a column to NULL that has a default, " \
                              "which this version of SQLite does not record reliably. Use SQLite 3.49 or newer, or remove the default")
      end

      private def catalog : Catalog
        version = SQLite.scalar(self, "PRAGMA schema_version")
        known = @catalog
        known && known.schema_version == version ? known : (@catalog = load_catalog(version))
      end

      private def load_catalog(version : Int64) : Catalog
        virtual = Set(String).new
        without_key = Set(String).new
        SQLite.query(self, "SELECT name, sql LIKE 'CREATE VIRTUAL %' FROM sqlite_master WHERE type = 'table'") do |row|
          (SQLite.integer(row, 1) == 1 ? virtual : without_key) << SQLite.text(row, 0)
        end
        keys = Hash(String, Array({String, Bool})).new { |hash, table| hash[table] = [] of {String, Bool} }
        SQLite.query(self, "SELECT m.name, c.type, c.\"notnull\" FROM sqlite_master m, pragma_table_info(m.name) c " \
                           "WHERE m.type = 'table' AND c.pk > 0") do |row|
          keys[SQLite.text(row, 0)] << {SQLite.text(row, 1), SQLite.integer(row, 2) == 1}
        end
        keys.each do |table, columns|
          rowid = columns.size == 1 && columns.first[0].compare("INTEGER", case_insensitive: true) == 0
          without_key.delete(table) if rowid || columns.all?(&.last)
        end
        uncertain, parents = SQLite.loses_defaults? ? load_uncertain : {Set({String, String}).new, Set(String).new}
        Catalog.new(version, virtual, without_key, uncertain, parents)
      end

      # Columns that can be NULL and have another default, and the tables whose
      # foreign keys can set them to NULL.
      private def load_uncertain : {Set({String, String}), Set(String)}
        columns = Set({String, String}).new
        parents = Set(String).new
        nullable = "FROM sqlite_master m, pragma_table_info(m.name) c WHERE m.type = 'table' AND m.sql NOT LIKE 'CREATE VIRTUAL %' " \
                   "AND c.\"notnull\" = 0 AND c.pk = 0 AND c.dflt_value IS NOT NULL AND upper(c.dflt_value) <> 'NULL'"
        SQLite.query(self, "SELECT m.name, c.name #{nullable}") { |row| columns << {SQLite.text(row, 0), SQLite.text(row, 1)} }
        return {columns, parents} if columns.empty?
        SQLite.query(self, "SELECT f.\"table\" FROM (SELECT m.name AS name, c.name AS col #{nullable}) t, pragma_foreign_key_list(t.name) f " \
                           "WHERE f.\"from\" = t.col AND 'SET NULL' IN (f.on_delete, f.on_update)") { |row| parents << SQLite.text(row, 0) }
        {columns, parents}
      end

      private def read_sequences : Array({String, Int64})
        sequences = [] of {String, Int64}
        return sequences if SQLite.scalar(self, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'sqlite_sequence'") == 0
        SQLite.query(self, "SELECT name, seq FROM sqlite_sequence ORDER BY name") do |row|
          sequences << {SQLite.text(row, 0), SQLite.integer(row, 1)}
        end
        sequences
      end

      # The same conversions as in the driver.
      private def encode(value) : Command::Value
        case value
        when Nil, Int64, Float64, String, Bytes then value
        when Bool                               then value ? 1_i64 : 0_i64
        when Int                                then value.to_i64
        when Float                              then value.to_f64
        when Time                               then value.in(SQLite3::TIME_ZONE).to_s(SQLite3::DATE_FORMAT_SUBSECOND)
        else                                         raise Unsupported.new("Cannot replicate a parameter of type #{value.class}")
        end
      end
    end

    # :nodoc:
    class ReplicatedStatement < SQLite3::Statement
      # The first two words, after comments.
      WORDS = /\A(?:\s|--[^\n]*(?:\n|\z)|\/\*.*?\*\/|;)*([a-z]+)(?:\s+([a-z]+))?/im

      enum Kind
        Begin
        BeginImmediate
        Commit
        Rollback
        Savepoint
        RollbackTo
        Release
        # Changes the schema
        Schema
        # Changes statistics, or numbers in the header of the file
        Maintenance
        # Concerns only this connection or file
        Local
        Other

        # Whether every node runs the statement itself.
        def definition? : Bool
          schema? || maintenance?
        end

        def self.of(sql : String) : Kind
          return Other unless match = ReplicatedStatement::WORDS.match(sql)
          second = match[2]?.try(&.upcase)
          case match[1].upcase
          when "BEGIN"                      then second.in?("IMMEDIATE", "EXCLUSIVE") ? BeginImmediate : Begin
          when "COMMIT", "END"              then Commit
          when "ROLLBACK"                   then sql.matches?(/\sTO\s/i) ? RollbackTo : Rollback
          when "SAVEPOINT"                  then Savepoint
          when "RELEASE"                    then Release
          when "CREATE", "DROP", "ALTER"    then second.in?("TEMP", "TEMPORARY") ? Local : Schema
          when "ANALYZE", "REINDEX"         then Maintenance
          when "PRAGMA"                     then sql.matches?(/\b(?:user_version|application_id)\s*[=(]/i) ? Maintenance : Local
          when "VACUUM", "ATTACH", "DETACH" then Local
          else                                   Other
          end
        end
      end

      getter kind : Kind
      getter writes = [] of Write
      # The schema that `writes` belongs to, once that matters.
      property schema_version : Int64?
      # Whether it can write to the replicated database.
      @writing = false

      def initialize(connection : ReplicatedConnection, command : String, @kind : Kind)
        super(connection, command)
      end

      def writes=(@writes : Array(Write)) : Nil
        @writing = case @kind
                   when .definition? then @writes.empty? || @writes.any?(&.database.!=("temp"))
                   when .other?
                     LibSQLite3.prostore_raft_readonly(self) == 0 && (@writes.empty? || @writes.any?(&.database.==("main")))
                   else false
                   end
      end

      private def replicated : ReplicatedConnection
        @connection.as(ReplicatedConnection)
      end

      protected def perform_exec(args : Enumerable) : DB::ExecResult
        connection = replicated
        case @kind
        in .begin_immediate? then connection.begin_immediate { super(args) }
        in .commit?          then connection.commit { super(args) }
        in .rollback?        then connection.rollback { super(args) }
        in .savepoint?       then connection.savepoint(savepoint_name) { super(args) }
        in .rollback_to?     then connection.rollback_to(savepoint_name) { super(args) }
        in .release?         then connection.release_savepoint(savepoint_name) { super(args) }
        in .begin?, .schema?, .maintenance?, .local?, .other?
          connection.raise_if_aborted
          return super(args) unless @writing
          connection.write(self, args) { super(args) }
        end
      end

      protected def perform_query(args : Enumerable) : DB::ResultSet
        connection = replicated
        connection.raise_if_aborted
        unless @writing || @kind.in?(Kind::BeginImmediate, Kind::Commit, Kind::Rollback, Kind::Savepoint, Kind::RollbackTo, Kind::Release)
          return super(args)
        end
        raise Unsupported.new("Use `exec` for this statement in a replicated database: #{command}") unless @writing && @kind.other?
        _, single = connection.write_with_rows(self, args) { super(args) }
        WrittenRows.new(self, single)
      end

      # `ROLLBACK TO SAVEPOINT "a"` → `a`, in lower case since names ignore it
      private def savepoint_name : String
        command.strip.rstrip(';').rstrip.split(/\s+/).last.strip("\"`[]'").downcase
      end
    end

    # :nodoc:
    # The rows of `INSERT … RETURNING` and the like.
    class WrittenRows < SQLite3::ResultSet
      @failed = false

      # *single*: the statement has a transaction of its own, which ends with it.
      def initialize(statement : ReplicatedStatement, @single : Bool)
        super(statement)
      end

      # Not `move_next`, which `prostore/prometheus` changes in all subclasses.
      private def step
        code = super
        @failed = true unless code.row? || code.done?
        code
      end

      protected def do_close
        LibSQLite3.reset(self)
        begin
          sqlite3_statement.connection.as(ReplicatedConnection).finish_single_write(@failed) if @single
        ensure
          super
        end
      end
    end
  end
end
