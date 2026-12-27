require "./spec_helper"

private class ConstrainedBefore < Prostore::Model
  table_name "constrained_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

private class ConstrainedAfter < Prostore::Model
  table_name "constrained_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :created_at, Time, default: :CURRENT_TIMESTAMP
end

describe "SQLite: adding a field with a computed default to an empty table" do
  it "keeps constraints that prostore does not manage" do
    path = File.tempname("prostore-constraints", ".db")
    conn = Prostore::Connection.open("sqlite3://#{path}")
    begin
      Prostore.migrate(conn, [ConstrainedBefore] of Prostore::Model.class)
      sql = conn.db.query_one("SELECT sql FROM sqlite_master WHERE name = 'constrained_item'", as: String)
      conn.db.exec("DROP TABLE constrained_item")
      conn.db.exec("#{sql.rstrip.rchop(")")}, UNIQUE (name))")

      Prostore.migrate(conn, [ConstrainedAfter] of Prostore::Model.class)

      conn.db.exec("INSERT INTO constrained_item (name) VALUES ('a')")
      expect_raises(SQLite3::Exception, /UNIQUE/) do
        conn.db.exec("INSERT INTO constrained_item (name) VALUES ('a')")
      end
    ensure
      conn.close
      File.delete?(path)
    end
  end
end
