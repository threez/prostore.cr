require "./spec_helper"

# A SQLite table rebuild must reproduce what introspection does not report.

enum RebuildCheckA
  A
  B
end

enum RebuildCheckWide
  A
  B
  C
end

@[Flags]
enum RebuildCheckFlags
  Read
  Write
end

private class RebuildRef < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
end

private class RebuildRules < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :x, RebuildCheckA
  field 3, :y, RebuildCheckA, naming: :snake_case, default: SQL.expr("'a'")
  field 4, :z, RebuildCheckA, as: :int, default: SQL.expr("0")
  field 5, :f, RebuildCheckFlags, default: SQL.expr("0")
  field 6, :s, String, default: SQL.expr("lower('ABC')")
  field 7, :n, Int64, default: -1
  field 8, :t, String, default: "it's"
  field 9, :b, Bool, default: true
  field 10, :ref_id, Int64?
  foreign_key 1, [:ref_id], references: RebuildRef
end

private class RebuildRulesWide < Prostore::Model
  table_name "rebuild_rules"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :x, RebuildCheckWide
  field 3, :y, RebuildCheckA, naming: :snake_case, default: SQL.expr("'a'")
  field 4, :z, RebuildCheckA, as: :int, default: SQL.expr("0")
  field 5, :f, RebuildCheckFlags, default: SQL.expr("0")
  field 6, :s, String, default: SQL.expr("lower('ABC')")
  field 7, :n, Int64, default: -1
  field 8, :t, String, default: "it's"
  field 9, :b, Bool, default: true
  field 10, :ref_id, Int64?
  foreign_key 1, [:ref_id], references: RebuildRef, name: "rebuild_rules_ref_id_fkey"
  field 11, :added, RebuildCheckA, default: SQL.expr("'A'"), backfill: SQL.expr("'B'")
end

private def rules_migrate(conn, *models)
  list = [] of Prostore::Model.class
  models.each { |model| list << model }
  Prostore::Migration::Runner.migrate(conn, list)
end

private def rules_sql(conn) : String
  conn.scalar("SELECT sql FROM sqlite_master WHERE name = 'rebuild_rules'").as(String)
end

describe "SQLite rebuild constraints" do
  it "keeps enum checks, expression defaults and foreign-key names" do
    with_sqlite_connection do |conn|
      rules_migrate(conn, RebuildRef, RebuildRules)
      conn.exec("INSERT INTO rebuild_rules (x) VALUES ('A')")
      rules_migrate(conn, RebuildRef, RebuildRulesWide)

      # Widened, and every other enum column still checked.
      conn.exec("INSERT INTO rebuild_rules (x) VALUES ('C')")
      ["x = 'D'", "y = 'A'", "z = 7", "f = 4", "added = 'C'"].each do |assignment|
        expect_raises(SQLite3::Exception, /CHECK constraint failed/) do
          conn.exec("UPDATE rebuild_rules SET #{assignment}")
        end
      end

      conn.scalar("SELECT s || n || t || b FROM rebuild_rules WHERE x = 'C'").should eq("abc-1it's1")
      conn.scalar("SELECT added FROM rebuild_rules WHERE x = 'A'").should eq("B")
      rules_sql(conn).should contain(%(CONSTRAINT "rebuild_rules_ref_id_fkey"))
    end
  end

  it "keeps defaults of unmanaged columns" do
    with_sqlite_connection do |conn|
      rules_migrate(conn, RebuildRef, RebuildRules)
      conn.exec(%(ALTER TABLE rebuild_rules ADD COLUMN quoted TEXT DEFAULT "word one"))
      conn.exec("ALTER TABLE rebuild_rules ADD COLUMN bare TEXT DEFAULT word")
      rules_migrate(conn, RebuildRef, RebuildRulesWide)
      conn.exec("INSERT INTO rebuild_rules (x) VALUES ('C')")
      conn.scalar("SELECT quoted || bare FROM rebuild_rules").should eq("word oneword")
    end
  end
end
