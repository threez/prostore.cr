require "db"
require "sqlite3"
require "./errors"

# Functions that the sqlite3 shard does not bind. The session functions need a
# SQLite built with SQLITE_ENABLE_SESSION and SQLITE_ENABLE_PREUPDATE_HOOK.
lib LibSQLite3
  type ProstoreSession = Void*
  alias ProstoreAuthorizer = (Void*, Int32, UInt8*, UInt8*, UInt8*, UInt8*) -> Int32

  fun prostore_raft_session_create = sqlite3session_create(db : SQLite3, schema : UInt8*, session : ProstoreSession*) : Int32
  fun prostore_raft_session_attach = sqlite3session_attach(session : ProstoreSession, table : UInt8*) : Int32
  fun prostore_raft_session_filter = sqlite3session_table_filter(session : ProstoreSession, filter : (Void*, UInt8*) -> Int32, context : Void*) : Void
  fun prostore_raft_session_changeset = sqlite3session_changeset(session : ProstoreSession, size : Int32*, data : Void**) : Int32
  fun prostore_raft_session_delete = sqlite3session_delete(session : ProstoreSession) : Void
  fun prostore_raft_apply = sqlite3changeset_apply_v2(db : SQLite3, size : Int32, data : Void*, filter : (Void*, UInt8*) -> Int32, conflict : (Void*, Int32, Void*) -> Int32, context : Void*, rebase : Void**, rebase_size : Int32*, flags : Int32) : Int32
  fun prostore_raft_change = sqlite3changeset_op(change : Void*, table : UInt8**, columns : Int32*, action : Int32*, indirect : Int32*) : Int32
  fun prostore_raft_change_old = sqlite3changeset_old(change : Void*, column : Int32, value : Void**) : Int32
  fun prostore_raft_change_conflict = sqlite3changeset_conflict(change : Void*, column : Int32, value : Void**) : Int32
  fun prostore_raft_value_type = sqlite3_value_type(value : Void*) : Int32
  fun prostore_raft_value_int64 = sqlite3_value_int64(value : Void*) : Int64
  fun prostore_raft_value_double = sqlite3_value_double(value : Void*) : Float64
  fun prostore_raft_value_blob = sqlite3_value_blob(value : Void*) : UInt8*
  fun prostore_raft_value_bytes = sqlite3_value_bytes(value : Void*) : Int32
  fun prostore_raft_authorizer = sqlite3_set_authorizer(db : SQLite3, callback : ProstoreAuthorizer, context : Void*) : Int32
  fun prostore_raft_readonly = sqlite3_stmt_readonly(statement : Statement) : Int32
  fun prostore_raft_autocommit = sqlite3_get_autocommit(db : SQLite3) : Int32
  fun prostore_raft_db_status = sqlite3_db_status(db : SQLite3, op : Int32, current : Int32*, highest : Int32*, reset : Int32) : Int32
  fun prostore_raft_serialize = sqlite3_serialize(db : SQLite3, schema : UInt8*, size : Int64*, flags : UInt32) : UInt8*
  fun prostore_raft_deserialize = sqlite3_deserialize(db : SQLite3, schema : UInt8*, data : UInt8*, size : Int64, capacity : Int64, flags : UInt32) : Int32
  fun prostore_raft_free = sqlite3_free(pointer : Void*) : Void
end

module Prostore
  module Raft
    # :nodoc:
    # The table with the version of the local copy. It is not replicated itself:
    # every node updates it when it applies a command.
    STATE_TABLE = "__prostore_raft"

    # :nodoc:
    # Thin wrappers around the C functions, for any SQLite connection.
    module SQLite
      extend self

      # All foreign key actions are part of the changes already.
      CHANGESETAPPLY_FKNOACTION = 0x0008
      CHANGESET_DATA            =      1
      CHANGESET_REPLACE         =      1
      CHANGESET_ABORT           =      2
      DBSTATUS_DEFERRED_FKS     =     10
      TYPE_INTEGER              =      1
      TYPE_FLOAT                =      2
      TYPE_NULL                 =      5
      DESERIALIZE_READONLY      =  4_u32

      def execute(db : SQLite3::Connection, sql : String) : Nil
        check db, LibSQLite3.exec(db, sql, nil, nil, nil)
      end

      # Goes around crystal-db, so that such queries neither count as those of the
      # application, nor give the connection back to the pool.
      def query(db : SQLite3::Connection, sql : String, & : LibSQLite3::Statement ->) : Nil
        check db, LibSQLite3.prepare_v2(db, sql, sql.bytesize + 1, out statement, nil)
        begin
          loop do
            case LibSQLite3::Code.new(LibSQLite3.step(statement))
            when .row?  then yield statement
            when .done? then break
            else             raise SQLite3::Exception.new(db)
            end
          end
        ensure
          LibSQLite3.finalize(statement)
        end
      end

      def integer(row : LibSQLite3::Statement, column : Int32) : Int64
        LibSQLite3.column_int64(row, column)
      end

      def text(row : LibSQLite3::Statement, column : Int32) : String
        text = LibSQLite3.column_text(row, column)
        text.null? ? "" : String.new(text)
      end

      def scalar(db : SQLite3::Connection, sql : String) : Int64
        result = 0_i64
        query(db, sql) { |row| result = integer(row, 0) }
        result
      end

      # Version and lineage of the copy.
      def state(db : SQLite3::Connection) : {UInt64, UInt64}
        result = {0_u64, 0_u64}
        query(db, "SELECT version, lineage FROM #{STATE_TABLE}") do |row|
          result = {integer(row, 0).to_u64, integer(row, 1).to_u64!}
        end
        result
      end

      def check(db : SQLite3::Connection, code : Int32) : Nil
        raise SQLite3::Exception.new(db) unless code == 0
      end

      def in_transaction?(db : SQLite3::Connection) : Bool
        LibSQLite3.prostore_raft_autocommit(db) == 0
      end

      # Whether COMMIT would fail because of deferred foreign keys.
      def deferred_violations?(db : SQLite3::Connection) : Bool
        current = highest = 0
        check db, LibSQLite3.prostore_raft_db_status(db, DBSTATUS_DEFERRED_FKS, pointerof(current), pointerof(highest), 0)
        current != 0
      end

      # Applies changed rows inside the open transaction. Any conflict means that
      # this copy is not the one the changes were made on.
      def apply(db : SQLite3::Connection, changes : Bytes) : Nil
        conflict = 0
        code = LibSQLite3.prostore_raft_apply(db, changes.size, changes.to_unsafe.as(Void*), nil,
          ->(context : Void*, kind : Int32, change : Void*) {
            if kind == CHANGESET_DATA && SQLite.only_unknown_defaults?(change)
              CHANGESET_REPLACE
            else
              context.as(Int32*).value = kind
              CHANGESET_ABORT
            end
          }, pointerof(conflict).as(Void*), nil, nil, CHANGESETAPPLY_FKNOACTION)
        return if code == 0
        reason = conflict == 0 ? SQLite3::Exception.new(db).message : "conflict #{conflict}"
        raise Diverged.new("Cannot apply the changes of another node (#{reason}): this copy of the database differs")
      end

      # Before 3.47 or so, SQLite records NULL as the old value of a column that
      # was added with a default, if the row was not written since. That does no
      # harm, as the new values are right. Any other difference does.
      # :nodoc:
      def only_unknown_defaults?(change : Void*) : Bool
        table = Pointer(UInt8).null
        columns = action = indirect = 0
        LibSQLite3.prostore_raft_change(change, pointerof(table), pointerof(columns), pointerof(action), pointerof(indirect))
        (0...columns).all? do |column|
          old = current = Pointer(Void).null
          LibSQLite3.prostore_raft_change_old(change, column, pointerof(old))
          LibSQLite3.prostore_raft_change_conflict(change, column, pointerof(current))
          old.null? || LibSQLite3.prostore_raft_value_type(old) == TYPE_NULL || same?(old, current)
        end
      end

      private def same?(a : Void*, b : Void*) : Bool
        return false if b.null?
        type = LibSQLite3.prostore_raft_value_type(a)
        return false unless type == LibSQLite3.prostore_raft_value_type(b)
        case type
        when TYPE_INTEGER then LibSQLite3.prostore_raft_value_int64(a) == LibSQLite3.prostore_raft_value_int64(b)
        when TYPE_FLOAT   then LibSQLite3.prostore_raft_value_double(a) == LibSQLite3.prostore_raft_value_double(b)
        else                   content(a) == content(b)
        end
      end

      private def content(value : Void*) : Bytes
        data = LibSQLite3.prostore_raft_value_blob(value)
        data.null? ? Bytes.empty : Bytes.new(data, LibSQLite3.prostore_raft_value_bytes(value))
      end

      # Whether this SQLite does so. Setting such a column to NULL then looks like
      # no change at all.
      class_getter? loses_defaults : Bool do
        db = SQLite3::Connection.new(DB::Connection::Options.new, SQLite3::Connection::Options.new)
        begin
          execute(db, "CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t VALUES (1); ALTER TABLE t ADD COLUMN x DEFAULT 1")
          recorder = ChangeRecorder.new(db) { true }
          execute(db, "UPDATE t SET x = NULL")
          changes = recorder.changes
          recorder.close
          changes.empty?
        ensure
          db.close
        end
      end

      # A consistent copy of the whole database.
      def dump(db : SQLite3::Connection) : Bytes
        size = 0_i64
        data = LibSQLite3.prostore_raft_serialize(db, "main", pointerof(size), 0_u32)
        raise SQLite3::Exception.new(db) if data.null?
        image = Bytes.new(size)
        image.copy_from(data, size)
        LibSQLite3.prostore_raft_free(data.as(Void*))
        # An image in WAL mode cannot be opened in memory
        image[18] = image[19] = 1_u8
        image
      end

      # Opens a copy from `dump`, read-only and without a file.
      def with_image(image : Bytes, & : SQLite3::Connection -> T) : T forall T
        db = SQLite3::Connection.new(DB::Connection::Options.new, SQLite3::Connection::Options.new)
        begin
          check db, LibSQLite3.prostore_raft_deserialize(db, "main", image, image.size.to_i64, image.size.to_i64, DESERIALIZE_READONLY)
          yield db
        ensure
          db.close
        end
      end
    end

    # :nodoc:
    # Records which rows change on a connection.
    class ChangeRecorder
      # The rows of tables for which the block returns `false` are left out.
      def initialize(@db : SQLite3::Connection, &@filter : String -> Bool)
        SQLite.check @db, LibSQLite3.prostore_raft_session_create(@db, "main", out @session)
        @open = true
        LibSQLite3.prostore_raft_session_filter(@session, ->(context : Void*, table : UInt8*) {
          context.as(ChangeRecorder).includes?(String.new(table)) ? 1 : 0
        }, self.as(Void*))
        SQLite.check @db, LibSQLite3.prostore_raft_session_attach(@session, nil)
      end

      protected def includes?(table : String) : Bool
        @filter.call(table)
      end

      # The changes so far, compared with the start. Empty if there are none.
      def changes : Bytes
        size = 0
        data = Pointer(Void).null
        SQLite.check @db, LibSQLite3.prostore_raft_session_changeset(@session, pointerof(size), pointerof(data))
        changes = Bytes.new(size)
        changes.copy_from(data.as(UInt8*), size) if size > 0
        LibSQLite3.prostore_raft_free(data)
        changes
      end

      def close : Nil
        return unless @open
        @open = false
        LibSQLite3.prostore_raft_session_delete(@session)
      end
    end
  end
end
