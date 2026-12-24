require "./spec_helper"

# Step ordering, reused names, changed definitions, aborts and crashes.

enum MsColor
  Red
  Blue
end

enum MsColorWide
  Red
  Blue
  Green
end

private class MsParent < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
end

private class MsBase < Prostore::Model
  table_name "ms_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, String
  field 3, :b, String
  field 4, :parent_id, Int64?
  index 1, [:b]
  foreign_key 1, [:parent_id], references: MsParent, on_delete: :restrict
end

private class MsRemoved < Prostore::Model
  table_name "ms_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, String
  reserved 3
  reserved 4
  reserved_index 1
  reserved_foreign_key 1
end

private class MsSwapped < Prostore::Model
  table_name "ms_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :b, String
  field 3, :a, String
  field 4, :parent_id, Int64?
  reserved_index 1
  foreign_key 1, [:parent_id], references: MsParent, on_delete: :restrict
end

private class MsReused < Prostore::Model
  table_name "ms_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :old_a, String
  reserved 3
  field 4, :parent_id, Int64?
  field 5, :a, String, default: "new", backfill: SQL.expr("old_a || '!'")
  field 6, :b, Int64?
  reserved_index 1
  index 2, [:b]
  foreign_key 1, [:parent_id], references: MsParent, on_delete: :restrict
end

private class MsBadReplace < Prostore::Model
  table_name "ms_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, String
  reserved 3
  field 4, :parent_id, Int64?
  field 5, :b, Int64, backfill: SQL.expr("CAST(b AS BIGINT)")
  reserved_index 1
  foreign_key 1, [:parent_id], references: MsParent, on_delete: :restrict
end

private class MsUniqueIndex < Prostore::Model
  table_name "ms_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, String
  field 3, :b, String
  field 4, :parent_id, Int64?
  reserved_index 1
  index 2, [:b], unique: true
  foreign_key 1, [:parent_id], references: MsParent, on_delete: :restrict
end

private class MsFkChanged < Prostore::Model
  table_name "ms_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, String
  field 3, :b, String
  field 4, :parent_id, Int64?
  index 1, [:b]
  foreign_key 1, [:parent_id], references: MsParent, on_delete: :cascade
end

private class MsFkReplaced < Prostore::Model
  table_name "ms_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, String
  field 3, :b, String
  field 4, :parent_id, Int64?
  index 1, [:b]
  reserved_foreign_key 1
  foreign_key 2, [:parent_id], references: MsParent, on_delete: :cascade
end

private class MsFkColumnRenamed < Prostore::Model
  table_name "ms_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, String
  field 3, :b, String
  field 4, :owner_id, Int64?
  index 1, [:b]
  foreign_key 1, [:owner_id], references: MsParent, on_delete: :restrict
end

private class MsIndexA < Prostore::Model
  table_name "ms_index"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, String
  field 3, :b, String
  field 4, :data, JSON::Any?
  index 1, [:a, :b], unique: true
  index 2, [:a], name: "ms_custom"
  json_index 3, :data, :k
end

private class MsIndexRenamed < Prostore::Model
  table_name "ms_index"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :b, String
  field 3, :a, String
  field 4, :body, JSON::Any?
  index 1, [:b, :a], unique: true
  index 2, [:b], name: "ms_custom"
  json_index 3, :body, :k
end

private class MsIndexOther < Prostore::Model
  table_name "ms_index"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :b, String
  field 3, :a, String
  field 4, :body, JSON::Any?
  index 1, [:a, :b], unique: true
  index 2, [:b], name: "ms_custom"
  json_index 3, :body, :k
end

private class MsPartialA < Prostore::Model
  table_name "ms_partial"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :a, Int64
  field 4, :b, Int64
  field 5, :state, String
  index 1, [:name], unique: true, name: "ms_partial_name", where: SQL.expr("a > 0 AND b = 0 AND state <> 'state'")
end

# Swaps two names, and uses a keyword as the new name of the third.
private class MsPartialRenamed < Prostore::Model
  table_name "ms_partial"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :b, Int64
  field 4, :a, Int64
  field 5, :order, String
  index 1, [:name], unique: true, name: "ms_partial_name", where: SQL.expr(%(b > 0 AND a = 0 AND "order" <> 'state'))
end

private class MsPartialIndexRenamed < Prostore::Model
  table_name "ms_partial"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :b, Int64
  field 4, :a, Int64
  field 5, :order, String
  index 1, [:name], unique: true, name: "ms_partial_other", where: SQL.expr(%(b > 0 AND a = 0 AND "order" <> 'state'))
end

# Still has the condition from before the renames.
private class MsPartialStale < Prostore::Model
  table_name "ms_partial"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :b, Int64
  field 4, :a, Int64
  field 5, :state, String
  index 1, [:name], unique: true, name: "ms_partial_name", where: SQL.expr("a > 0 AND b = 0 AND state <> 'state'")
end

private class MsDefaultA < Prostore::Model
  table_name "ms_default"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :level, String, default: "low"
end

private class MsDefaultB < Prostore::Model
  table_name "ms_default"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :level, String, default: "high"
end

private class MsDefaultNone < Prostore::Model
  table_name "ms_default"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :level, String
end

private class MsEnumA < Prostore::Model
  table_name "ms_enum"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :color, MsColor
end

private class MsEnumRenamed < Prostore::Model
  table_name "ms_enum"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :shade, MsColor
end

private class MsEnumWide < Prostore::Model
  table_name "ms_enum"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :shade, MsColorWide
end

private class MsLambdaBase < Prostore::Model
  table_name "ms_lambda"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :active, Bool
  field 3, :amount, BigDecimal
end

private class MsLambda < Prostore::Model
  table_name "ms_lambda"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :active, Bool
  field 3, :amount, BigDecimal
  field 4, :color, MsColor, backfill: ->(row : MsLambda) { row.active ? MsColor::Red : MsColor::Blue }
  field 5, :double, BigDecimal, backfill: ->(row : MsLambda) { row.amount + row.amount }
end

private class MsLambdaNil < Prostore::Model
  table_name "ms_lambda"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :active, Bool
  field 3, :amount, BigDecimal
  field 4, :label, String, backfill: ->(_row : MsLambdaNil) { nil.as(String?) }
end

private class MsLambdaFixed < Prostore::Model
  table_name "ms_lambda"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :active, Bool
  field 3, :amount, BigDecimal
  field 4, :label, String, default: "d", backfill: "filled"
end

private def ms_migrate(conn, *models)
  Prostore::Migration::Runner.migrate(conn, models.to_a.map(&.as(Prostore::Model.class)))
end

private def ms_columns(conn, table)
  conn.adapter.introspect_table(table).columns.map(&.name).sort!
end

private def ms_seed(backend, conn)
  ms_migrate(conn, MsParent, MsBase)
  backend.exec(conn, "INSERT INTO ms_item (a, b) VALUES (?, ?)", "1", "2")
end

private def ms_lambda_seed(backend, conn)
  ms_migrate(conn, MsLambdaBase)
  [true, false].each do |active|
    row = MsLambdaBase.new
    row.active = active
    row.amount = BigDecimal.new("1.5")
    row.save
  end
end

BACKENDS.each do |backend|
  describe "#{backend.name}: migration safety" do
    it "removes a column together with its index and foreign key" do
      backend.with_connection do |conn|
        ms_seed(backend, conn)
        ms_migrate(conn, MsParent, MsRemoved)
        ms_columns(conn, "ms_item").should eq(["a", "id"])
      end
    end

    it "swaps two column names" do
      backend.with_connection do |conn|
        ms_seed(backend, conn)
        ms_migrate(conn, MsParent, MsSwapped)
        backend.query_one(conn, "SELECT b FROM ms_item", as: String).should eq("1")
        backend.query_one(conn, "SELECT a FROM ms_item", as: String).should eq("2")
        ms_columns(conn, "ms_item").should eq(["a", "b", "id", "parent_id"])
      end
    end

    it "reuses the names of renamed and dropped columns" do
      backend.with_connection do |conn|
        ms_seed(backend, conn)
        ms_migrate(conn, MsParent, MsReused)
        backend.query_one(conn, "SELECT a FROM ms_item", as: String).should eq("1!")
        backend.query_one(conn, "SELECT old_a FROM ms_item", as: String).should eq("1")
        ms_columns(conn, "ms_item").should eq(["a", "b", "id", "old_a", "parent_id"])
        ms_migrate(conn, MsParent, MsReused)
        backend.query_one(conn, "SELECT COUNT(*) FROM prostore_migration", as: Int64).should eq(2)
      end
    end

    it "keeps the replaced column's data if the backfill does not work" do
      backend.with_connection do |conn|
        ms_seed(backend, conn)
        expect_raises(Exception) { ms_migrate(conn, MsParent, MsBadReplace) }
        backend.query_one(conn, "SELECT prostore_old_3 FROM ms_item", as: String).should eq("2")
      end
    end

    it "replaces an index by one with the same name" do
      backend.with_connection do |conn|
        ms_seed(backend, conn)
        ms_migrate(conn, MsParent, MsUniqueIndex)
        conn.adapter.introspect_table("ms_item").indexes.map { |idx| {idx.name, idx.unique} }
          .should eq([{"ms_item_b_idx", true}])
      end
    end

    it "rejects a changed foreign key and accepts a new tag" do
      backend.with_connection do |conn|
        ms_seed(backend, conn)
        expect_raises(Prostore::SchemaError, /Foreign key tag 1 on ms_item: on_delete changed/) do
          ms_migrate(conn, MsParent, MsFkChanged)
        end
        ms_migrate(conn, MsParent, MsFkReplaced)
        conn.adapter.introspect_table("ms_item").foreign_keys.map(&.on_delete).should eq([:cascade])
      end
    end

    it "accepts a renamed foreign-key column" do
      backend.with_connection do |conn|
        ms_seed(backend, conn)
        2.times { ms_migrate(conn, MsParent, MsFkColumnRenamed) }
        backend.query_one(conn, "SELECT fk_columns FROM prostore_schema WHERE kind = ?", "foreign_key", as: String)
          .should eq(%(["owner_id"]))
      end
    end

    it "keeps the indexes of renamed columns" do
      backend.with_connection do |conn|
        ms_migrate(conn, MsIndexA)
        2.times { ms_migrate(conn, MsIndexRenamed) }
        backend.query_one(conn, "SELECT COUNT(*) FROM prostore_migration", as: Int64).should eq(2)
        indexes = conn.adapter.introspect_table("ms_index").indexes
        indexes.find!(&.name.==("ms_index_b_a_idx")).columns.should eq(["b", "a"])
        indexes.find!(&.name.==("ms_custom")).columns.should eq(["b"])
        indexes.size.should eq(3)

        # Other columns are still refused.
        expect_raises(Prostore::SchemaError, /Index tag 1 on ms_index: column set changed/) do
          ms_migrate(conn, MsIndexOther)
        end
        # The stored definition is used to create a dropped index again.
        conn.exec("DROP INDEX ms_custom")
        ms_migrate(conn, MsIndexRenamed)
        conn.adapter.introspect_table("ms_index").indexes.find!(&.name.==("ms_custom")).columns.should eq(["b"])
      end
    end

    it "follows renamed columns in the condition of a partial index" do
      backend.with_connection do |conn|
        ms_migrate(conn, MsPartialA)
        expect_raises(Prostore::SchemaError, /Index tag 1 on ms_partial: WHERE clause changed/) do
          ms_migrate(conn, MsPartialStale)
        end
        2.times { ms_migrate(conn, MsPartialRenamed) }
        backend.query_one(conn, "SELECT COUNT(*) FROM prostore_migration", as: Int64).should eq(2)

        insert = ->(b : Int32, a : Int32) do
          conn.exec(%(INSERT INTO ms_partial (name, b, a, "order") VALUES ('n', #{b}, #{a}, 'x')))
        end
        check = -> do
          conn.exec("DELETE FROM ms_partial")
          insert.call(1, 0)
          insert.call(0, 1)
          insert.call(0, 1)
          expect_raises(Exception, /unique/i) { insert.call(1, 0) }
        end
        check.call
        # The stored definition is used to create a dropped index again.
        conn.exec("DROP INDEX ms_partial_name")
        conn.exec("DELETE FROM ms_partial")
        ms_migrate(conn, MsPartialRenamed)
        check.call
        ms_migrate(conn, MsPartialIndexRenamed)
        check.call
        conn.adapter.introspect_table("ms_partial").indexes.map(&.name).should eq(["ms_partial_other"])
      end
    end

    it "applies a changed default to new rows" do
      backend.with_connection do |conn|
        ms_migrate(conn, MsDefaultA)
        backend.exec(conn, "INSERT INTO ms_default (name) VALUES (?)", "x")
        ms_migrate(conn, MsDefaultB)
        backend.exec(conn, "INSERT INTO ms_default (name) VALUES (?)", "y")
        backend.query_one(conn, "SELECT level FROM ms_default WHERE name = ?", "x", as: String).should eq("low")
        backend.query_one(conn, "SELECT level FROM ms_default WHERE name = ?", "y", as: String).should eq("high")

        2.times { ms_migrate(conn, MsDefaultNone) }
        backend.query_one(conn, "SELECT COUNT(*) FROM prostore_migration", as: Int64).should eq(3)
        expect_raises(Exception) { backend.exec(conn, "INSERT INTO ms_default (name) VALUES (?)", "z") }
      end
    end

    it "widens an enum after its column was renamed" do
      backend.with_connection do |conn|
        ms_migrate(conn, MsEnumA)
        ms_migrate(conn, MsEnumRenamed)
        ms_migrate(conn, MsEnumWide)
        backend.exec(conn, "INSERT INTO ms_enum (shade) VALUES (?)", "Green")
        expect_raises(Exception) { backend.exec(conn, "INSERT INTO ms_enum (shade) VALUES (?)", "Pink") }
      end
    end

    it "runs backfill lambdas with converted types" do
      backend.with_connection do |conn|
        ms_lambda_seed(backend, conn)
        ms_migrate(conn, MsLambda)
        rows = MsLambda.all.order_by(:id).to_a
        rows.map(&.color).should eq([MsColor::Red, MsColor::Blue])
        rows.map(&.double).should eq([BigDecimal.new(3), BigDecimal.new(3)])
      end
    end

    it "stops a nil backfill, and continues with a fixed model after an abort" do
      backend.with_connection do |conn|
        ms_lambda_seed(backend, conn)
        expect_raises(Prostore::MigrationError, /returned nil/) { ms_migrate(conn, MsLambdaNil) }
        id = backend.query_one(conn, "SELECT MAX(id) FROM prostore_migration", as: Int64)
        Prostore::Migration::CLI.abort(conn, id, IO::Memory.new)

        2.times { ms_migrate(conn, MsLambdaFixed) }
        backend.query_one(conn, "SELECT COUNT(*) FROM ms_lambda WHERE label = ?", "filled", as: Int64).should eq(2)
        column = conn.adapter.introspect_table("ms_lambda").columns.find!(&.name.==("label"))
        column.nullable.should be_false
        column.default_text.to_s.should contain("d")
      end
    end

    it "undoes a step when the lease is lost while it runs" do
      backend.with_connection do |conn|
        ms_migrate(conn, MsParent)
        conn.with_connection do |db_conn|
          step = Prostore::Steps::Kind::DropTable.new("ms_parent")
          expect_raises(Exception, "lost") do
            Prostore::Steps::Executor.execute(conn.adapter, db_conn, step) { raise "lost" }
          end
        end
        conn.adapter.introspect_table_names.should contain("ms_parent")
      end
    end

    it "does not overwrite the state of a migration that another runner owns" do
      backend.with_connection do |conn|
        ms_migrate(conn, MsParent)
        id = backend.query_one(conn, "SELECT id FROM prostore_migration", as: Int64)
        backend.exec(conn, "UPDATE prostore_migration SET status = ?, claimed_by = ?", "running", "other")
        Prostore::Migration::State.mark_migration_failed(conn.adapter, conn.db, id, "me", "boom")
        Prostore::Migration::State.mark_migration_complete(conn.adapter, conn.db, id, "me")
        backend.query_one(conn, "SELECT status FROM prostore_migration", as: String).should eq("running")
        backend.query_one(conn, "SELECT claimed_by FROM prostore_migration", as: String).should eq("other")
      end
    end

    it "plans again if an old version saved a migration without steps" do
      backend.with_connection do |conn|
        ms_migrate(conn, MsParent)
        hash = Prostore::Migration::Runner.new(conn, [MsParent, MsBase] of Prostore::Model.class).compute_target_hash
        Prostore::Migration::State.insert_migration(conn.adapter, conn.db, "x", hash)
        ms_migrate(conn, MsParent, MsBase)
        conn.adapter.introspect_table_names.should contain("ms_item")
      end
    end
  end
end
