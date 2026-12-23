require "./spec_helper"
require "file_utils"

# Rebuild sequences and concurrent processes.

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
