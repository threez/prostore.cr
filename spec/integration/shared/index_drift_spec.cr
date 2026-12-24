require "./spec_helper"

# Indexes that were changed outside of prostore (ADR-0010).

private class IdThing < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, Int64
  field 3, :b, Int64
  field 4, :data, JSON::Any?
  index 1, [:a], unique: true, name: "id_plain"
  index 2, [:a, :b], name: "id_partial", where: SQL.expr("b > 0")
  json_index 3, :data, :k, name: "id_json"
end

private class IdThingReserved < Prostore::Model
  table_name "id_thing"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, Int64
  field 3, :b, Int64
  field 4, :data, JSON::Any?
  reserved_index 1
  index 2, [:a, :b], name: "id_partial", where: SQL.expr("b > 0")
  json_index 3, :data, :k, name: "id_json"
end

private def id_migrate(conn, model = IdThing)
  Prostore.migrate(conn, [model] of Prostore::Model.class)
end

private def id_indexes(conn) : Array(String)
  conn.adapter.introspect_table("id_thing").indexes.map(&.name).sort!
end

private def id_replace(conn, name : String, sql : String)
  conn.exec("DROP INDEX #{name}")
  conn.exec(sql)
end

ID_NAMES = ["id_json", "id_partial", "id_plain"]

BACKENDS.each do |backend|
  describe "#{backend.name}: index drift" do
    {
      "other columns"       => {"id_plain", "CREATE UNIQUE INDEX id_plain ON id_thing (b)", /columns \(a → b\)/},
      "another order"       => {"id_partial", "CREATE INDEX id_partial ON id_thing (b, a) WHERE b > 0", /columns \(a, b → b, a\)/},
      "an expression"       => {"id_plain", "CREATE UNIQUE INDEX id_plain ON id_thing (a, abs(b))", /columns \(a → a, \(expression\)\)/},
      "a missing condition" => {"id_partial", "CREATE INDEX id_partial ON id_thing (a, b)", /WHERE clause/},
      "an added condition"  => {"id_plain", "CREATE UNIQUE INDEX id_plain ON id_thing (a)\nWHERE(b > 0)", /WHERE clause/},
      "another UNIQUE flag" => {"id_plain", "CREATE INDEX id_plain ON id_thing (a)", /UNIQUE flag/},
    }.each do |title, (name, sql, message)|
      it "refuses an index with #{title}, and creates it again once dropped" do
        backend.with_connection do |conn|
          id_migrate(conn)
          id_replace(conn, name, sql)
          expect_raises(Prostore::DriftError, message) { id_migrate(conn) }
          conn.exec("DROP INDEX #{name}")
          2.times { id_migrate(conn) }
          id_indexes(conn).should eq(ID_NAMES)
        end
      end
    end

    it "accepts the same index in another notation" do
      backend.with_connection do |conn|
        id_migrate(conn)
        id_replace(conn, "id_partial", %(create index id_partial on id_thing ("a", b)\nwhere ("b">0)))
        id_migrate(conn)
        backend.query_one(conn, "SELECT COUNT(*) FROM prostore_migration", as: Int64).should eq(1)
      end
    end

    it "renames a renamed index back" do
      backend.with_connection do |conn|
        id_migrate(conn)
        id_replace(conn, "id_plain", "CREATE UNIQUE INDEX other_plain ON id_thing (a)")
        id_replace(conn, "id_partial", "CREATE INDEX other_partial ON id_thing (a, b) WHERE b > 0")
        2.times { id_migrate(conn) }
        id_indexes(conn).should eq(ID_NAMES)
        backend.query_one(conn, "SELECT COUNT(*) FROM prostore_migration", as: Int64).should eq(2)
      end
    end

    it "renames an index back together with its column" do
      backend.with_connection do |conn|
        id_migrate(conn)
        id_replace(conn, "id_partial", "CREATE INDEX other_partial ON id_thing (a, b) WHERE b > 0")
        conn.exec("ALTER TABLE id_thing RENAME COLUMN b TO c")
        2.times { id_migrate(conn) }
        id_indexes(conn).should eq(ID_NAMES)
      end
    end

    it "drops a renamed index that is reserved now" do
      backend.with_connection do |conn|
        id_migrate(conn)
        id_replace(conn, "id_plain", "CREATE UNIQUE INDEX other_plain ON id_thing (a)")
        2.times { id_migrate(conn, IdThingReserved) }
        id_indexes(conn).should eq(["id_json", "id_partial"])
      end
    end

    it "leaves similar indexes alone" do
      backend.with_connection do |conn|
        id_migrate(conn)
        conn.exec("DROP INDEX id_plain")
        conn.exec("DROP INDEX id_partial")
        conn.exec("CREATE INDEX x_not_unique ON id_thing (a)")
        conn.exec("CREATE UNIQUE INDEX x_descending ON id_thing (a DESC)")
        conn.exec("CREATE INDEX x_condition ON id_thing (a, b) WHERE b > 1")
        id_migrate(conn)
        id_indexes(conn).should eq(ID_NAMES + ["x_condition", "x_descending", "x_not_unique"])
      end
    end

    # Versions before 0.11 kept the old name in the stored condition.
    it "accepts a stored condition with the old name of a column" do
      backend.with_connection do |conn|
        id_migrate(conn)
        conn.exec("UPDATE prostore_schema SET index_where_sql = 'old > 0' WHERE current_name = 'id_partial'")
        rows = Prostore::Drift::SchemaTable.all(conn.adapter, conn.db)
        Prostore::Drift::Detector.detect(conn.adapter, conn.db, rows).ops.should be_empty
      end
    end
  end
end

unless ENV["PROSTORE_TEST_PG_ONLY"]?
  describe "sqlite: index drift" do
    it "refuses another condition, but not a UNIQUE constraint with the same columns" do
      BACKENDS.first.with_connection do |conn|
        id_migrate(conn)
        id_replace(conn, "id_partial", "CREATE INDEX id_partial ON id_thing (a, b) WHERE b > 1")
        expect_raises(Prostore::DriftError, /WHERE clause \("b > 0" → "b > 1"\)/) { id_migrate(conn) }

        id_replace(conn, "id_partial", "CREATE INDEX id_partial ON id_thing (a, b) WHERE b > 0")
        conn.exec("DROP TABLE id_thing")
        conn.exec("CREATE TABLE id_thing (id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, a INTEGER NOT NULL UNIQUE, b INTEGER NOT NULL, data TEXT)")
        id_migrate(conn)
        (ID_NAMES - id_indexes(conn)).should be_empty
      end
    end
  end
end
