require "./spec_helper"
require "file_utils"

# Rebuild sequences, crashes at every write, and concurrent processes.

enum MssKind
  A
  B
end

enum MssKindWide
  A
  B
  C
end

private class MssBase < Prostore::Model
  table_name "mss"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :kind, MssKind
end

private class MssWide < Prostore::Model
  table_name "mss"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :kind, MssKindWide
end

private class MssFull < Prostore::Model
  table_name "mss"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :sort, MssKindWide
  field 3, :label, String, default: "d", backfill: SQL.expr("'filled'")
  field 4, :kind, String?
  index 1, [:label]
end

private def mss_migrate(conn, *models)
  Prostore::Migration::Runner.migrate(conn, models.to_a.map(&.as(Prostore::Model.class)))
end

private def with_file_db(&)
  path = File.tempname("prostore", ".db")
  begin
    yield "sqlite3://#{path}?busy_timeout=5000"
  ensure
    FileUtils.rm_rf([path, "#{path}-wal", "#{path}-shm", "#{path}-journal"])
  end
end

# SQLite reports the last error of a statement again when it is closed.
private def with_crashing_connection(&)
  conn = Prostore::Connection.open("sqlite3::memory:?max_pool_size=1")
  yield conn
ensure
  begin
    conn.try &.close
  rescue ex : SQLite3::Exception
    raise ex unless ex.message == "crash"
  end
end

describe "SQLite migration safety" do
  it "does not reuse ids after a rebuild" do
    with_sqlite_connection do |conn|
      mss_migrate(conn, MssBase)
      conn.exec("INSERT INTO mss (id, kind) VALUES (1, 'A'), (50, 'A')")
      conn.exec("DELETE FROM mss WHERE id = 50")
      mss_migrate(conn, MssWide)
      conn.exec("INSERT INTO mss (kind) VALUES ('C')").last_insert_id.should eq(51)
      conn.scalar("SELECT COUNT(*) FROM sqlite_sequence").should eq(2)
    end
  end

  # A trigger makes the n-th write to the bookkeeping tables fail, which has
  # the same effect as a crash there: what was not committed is gone.
  it "can be resumed after a failure at any bookkeeping write" do
    failures = 0
    (1..200).each do |stop_at|
      finished = false
      with_crashing_connection do |conn|
        mss_migrate(conn, MssBase)
        conn.exec("INSERT INTO mss (kind) VALUES ('A')")
        conn.exec("CREATE TABLE writes (n INTEGER)")
        conn.exec("INSERT INTO writes VALUES (0)")
        {"prostore_migration", "prostore_migration_step", "prostore_schema"}.each do |table|
          {"INSERT", "UPDATE", "DELETE"}.each do |event|
            conn.exec("CREATE TRIGGER crash_#{table}_#{event} BEFORE #{event} ON #{table} BEGIN " \
                      "UPDATE writes SET n = n + 1; " \
                      "SELECT RAISE(ABORT, 'crash') WHERE (SELECT n FROM writes) = #{stop_at}; END")
          end
        end

        begin
          mss_migrate(conn, MssFull)
          finished = true
        rescue
          failures += 1
        end

        {"prostore_migration", "prostore_migration_step", "prostore_schema"}.each do |table|
          {"INSERT", "UPDATE", "DELETE"}.each { |event| conn.exec("DROP TRIGGER crash_#{table}_#{event}") }
        end
        # A crashed process leaves its lease behind.
        conn.exec("UPDATE prostore_migration SET claimed_by = NULL")

        mss_migrate(conn, MssFull)
        conn.scalar("SELECT label || sort FROM mss").should eq("filledA")
        conn.adapter.introspect_table("mss").columns.map(&.name).sort!.should eq(["id", "kind", "label", "sort"])
        conn.adapter.introspect_table("mss").indexes.map(&.name).should eq(["mss_label_idx"])
        conn.scalar("SELECT COUNT(*) FROM prostore_migration WHERE status <> 'complete'").should eq(0)
      end
      break if finished
    end
    failures.should be > 15
    failures.should be < 200
  end

  it "closes cleanly after it could not get the lock" do
    with_file_db do |url|
      first = Prostore::Connection.open(url)
      second = Prostore::Connection.open(url.sub("5000", "20"))
      first.with_connection do |db_conn|
        first.adapter.exclusive_transaction(db_conn) do
          expect_raises(SQLite3::Exception, /locked/) do
            second.with_connection { |other| second.adapter.exclusive_transaction(other) { nil } }
          end
        end
      end
      second.close
      first.close
    end
  end

  it "waits for another process that is planning" do
    with_file_db do |url|
      first = Prostore::Connection.open(url)
      second = Prostore::Connection.open(url.sub("5000", "50"))
      mss_migrate(first, MssBase)
      first.with_connection do |db_conn|
        first.adapter.exclusive_transaction(db_conn) do
          expect_raises(SQLite3::Exception, /locked/) { mss_migrate(second, MssWide) }
          # Nothing to do: no lock needed.
          mss_migrate(second, MssBase)
        end
      end
      mss_migrate(second, MssWide)
    ensure
      first.try &.close
      second.try &.close
    end
  end
end
