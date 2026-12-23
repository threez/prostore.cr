require "./spec_helper"

# Key types, converted types in predicates, paging and defaults.

enum QtLevel
  LowLevel
  HighLevel
end

@[Flags]
enum QtPerms
  Read
  Write
end

private class QtUuid < Prostore::Model
  table_name "qt_things"
  field 1, :key, UUID, primary: true
  field 2, :name, String
end

private class QtInt32 < Prostore::Model
  field 1, :number, Int32, primary: true, auto_increment: true
  field 2, :name, String
end

private class QtIdOnly < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
end

private class QtChild < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :thing_key, UUID
  field 3, :name, String
  foreign_key 1, [:thing_key], references: QtUuid, on_delete: :cascade
end

private class QtNode < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :parent_id, Int64?
  foreign_key 1, [:parent_id], references: QtNode
  table_name "qt_tree"
end

private class QtValues < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :token, UUID
  field 3, :amount, BigDecimal
  field 4, :level, QtLevel, naming: :snake_case
  field 5, :rank, QtLevel, as: :int
  field 6, :data, JSON::Any?
end

private class QtDefaults < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :member, QtLevel, naming: :snake_case, default: QtLevel::HighLevel
  field 3, :wire, QtLevel, naming: :snake_case, default: "high_level"
  field 4, :rank, QtLevel, as: :int, default: QtLevel::HighLevel
  field 5, :perms, QtPerms, default: QtPerms::Read | QtPerms::Write
  field 6, :amount, BigDecimal, default: 0
  field 7, :price, BigDecimal, default: "1.50"
  field 8, :count, Int64, default: 5_i64
  field 9, :data, JSON::Any, default: %({"a": 1})
end

private class QtBackfillBefore < Prostore::Model
  table_name "qt_backfill"
  field 1, :id, Int64, primary: true, auto_increment: true
end

private class QtBackfill < Prostore::Model
  table_name "qt_backfill"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :level, QtLevel, default: QtLevel::LowLevel, backfill: QtLevel::HighLevel
end

private def qt_migrate(conn, *models)
  Prostore::Migration::Runner.migrate(conn, models.to_a.map(&.as(Prostore::Model.class)))
end

private def qt_thing(name : String) : QtUuid
  thing = QtUuid.new
  thing.key = UUID.random
  thing.name = name
  thing.save
end

private def qt_value(amount : String, level : QtLevel) : QtValues
  row = QtValues.new
  row.token = UUID.random
  row.amount = BigDecimal.new(amount)
  row.level = level
  row.rank = level
  row.save
end

BACKENDS.each do |backend|
  describe "#{backend.name}: key types" do
    it "supports UUID primary keys" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtUuid)
        thing = qt_thing("a")
        other = qt_thing("b")
        QtUuid.find(thing.key).name.should eq("a")

        thing.name = "changed"
        thing.save
        QtUuid.find(thing.key).name.should eq("changed")
        QtUuid.find(other.key).name.should eq("b")

        thing.destroy
        QtUuid.find?(thing.key).should be_nil
        QtUuid.all.count.should eq(1)
      end
    end

    it "supports Int32 auto-increment keys that are not named id" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtInt32)
        row = QtInt32.new
        row.name = "x"
        row.save
        row.number.should eq(1)
        row.name = "y"
        row.save
        QtInt32.find(1).name.should eq("y")
      end
    end

    it "inserts a record that has only an auto-increment key" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtIdOnly)
        QtIdOnly.new.save.id.should eq(1)
        QtIdOnly.new.save.id.should eq(2)
      end
    end

    it "references models with a custom table name" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtUuid, QtChild, QtNode)
        conn.adapter.introspect_table("qt_child").foreign_keys.map(&.references_table).should eq(["qt_things"])
        conn.adapter.introspect_table("qt_tree").foreign_keys.map(&.references_table).should eq(["qt_tree"])
      end
    end
  end

  describe "#{backend.name}: record state" do
    it "raises when saving a deleted record, and can insert it again after destroy" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtUuid)
        thing = qt_thing("a")
        conn.exec("DELETE FROM qt_things")
        thing.name = "b"
        expect_raises(Prostore::Error, /no row with primary key/) { thing.save }

        thing.destroy
        thing.persisted?.should be_false
        thing.save
        QtUuid.find(thing.key).name.should eq("b")
      end
    end
  end

  describe "#{backend.name}: predicates" do
    it "compares UUID, BigDecimal and enum values" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtValues)
        low = qt_value("1.50", QtLevel::LowLevel)
        high = qt_value("20", QtLevel::HighLevel)

        ids = ->(query : Prostore::Query::Builder(QtValues)) { query.order_by(:id).to_a.map(&.id) }
        ids.call(QtValues.where(token: low.token)).should eq([low.id])
        ids.call(QtValues.where(token: [low.token, high.token])).should eq([low.id, high.id])
        ids.call(QtValues.where(amount: BigDecimal.new("1.5"))).should eq([low.id])
        ids.call(QtValues.where(Prostore::Q.eq(:level, QtLevel::HighLevel))).should eq([high.id])
        ids.call(QtValues.where(Prostore::Q.ne(:rank, QtLevel::HighLevel))).should eq([low.id])
        ids.call(QtValues.where(Prostore::Q.in(:level, [QtLevel::HighLevel, QtLevel::LowLevel]))).should eq([low.id, high.id])
        nested = Prostore::Q.any(
          Prostore::Q.eq(:token, high.token),
          Prostore::Q.not(Prostore::Q.eq(:level, QtLevel::HighLevel)))
        ids.call(QtValues.where(nested)).should eq([low.id, high.id])
        expect_raises(Prostore::Error, /not an enum column/) do
          QtValues.where(Prostore::Q.eq(:amount, QtLevel::HighLevel))
        end
      end
    end

    it "orders decimals by value or refuses" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtValues)
        qt_value("9", QtLevel::LowLevel)
        qt_value("10", QtLevel::LowLevel)
        if conn.adapter.orders_decimals?
          QtValues.where(Prostore::Q.gt(:amount, BigDecimal.new("9.5"))).count.should eq(1)
          QtValues.where(amount: BigDecimal.new(1)..BigDecimal.new("9.5")).count.should eq(1)
        else
          expect_raises(Prostore::Error, /alphabetically/) { QtValues.where(Prostore::Q.gt(:amount, BigDecimal.new("9.5"))) }
          expect_raises(Prostore::Error, /alphabetically/) { QtValues.where(amount: BigDecimal.new(1)..) }
        end
      end
    end

    it "qualifies columns that exist in both joined tables" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtUuid, QtChild)
        thing = qt_thing("parent")
        child = QtChild.new
        child.thing_key = thing.key
        child.name = "child"
        child.save

        QtUuid.all.joins(QtChild).where(name: "parent").count.should eq(1)
        QtUuid.all.joins(QtChild).where(name: "child").count.should eq(0)
        # A column of the joined table only.
        QtUuid.all.joins(QtChild).where(Prostore::Q.eq(:thing_key, thing.key)).count.should eq(1)
      end
    end
  end

  describe "#{backend.name}: paging" do
    it "counts and tests the selected page" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtIdOnly)
        5.times { QtIdOnly.new.save }
        QtIdOnly.all.limit(2).count.should eq(2)
        QtIdOnly.all.limit(2).offset(4).count.should eq(1)
        QtIdOnly.all.offset(3).count.should eq(2)
        QtIdOnly.where(id: 2_i64..).order_by(:id).limit(3).count.should eq(3)
        QtIdOnly.all.order_by(:id).count.should eq(5)
        QtIdOnly.all.order_by(:id).offset(3).to_a.map(&.id).should eq([4, 5])

        QtIdOnly.all.order_by(:id).exists?.should be_true
        QtIdOnly.where(id: 99_i64).exists?.should be_false
        QtIdOnly.where(id: 99_i64).empty?.should be_true
        QtIdOnly.all.offset(5).exists?.should be_false
        QtIdOnly.all.limit(0).exists?.should be_false
      end
    end
  end

  describe "#{backend.name}: typed defaults" do
    it "applies them through save and in the database" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtDefaults)
        QtDefaults.new.save
        conn.exec("INSERT INTO qt_defaults DEFAULT VALUES")

        rows = QtDefaults.all.order_by(:id).to_a
        rows.size.should eq(2)
        rows.each do |row|
          row.member.should eq(QtLevel::HighLevel)
          row.wire.should eq(QtLevel::HighLevel)
          row.rank.should eq(QtLevel::HighLevel)
          row.perms.should eq(QtPerms::Read | QtPerms::Write)
          row.amount.should eq(BigDecimal.new(0))
          row.price.should eq(BigDecimal.new("1.5"))
          row.count.should eq(5)
          row.data.not_nil!["a"].should eq(1)
        end
      end
    end

    it "backfills an enum member" do
      backend.with_connection do |conn|
        qt_migrate(conn, QtBackfillBefore)
        QtBackfillBefore.new.save
        qt_migrate(conn, QtBackfill)
        QtBackfill.new.save
        QtBackfill.all.order_by(:id).to_a.map(&.level).should eq([QtLevel::HighLevel, QtLevel::LowLevel])
      end
    end
  end
end

private class QtUnindexed < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a, String
  field 3, :b, String?
  field 4, :c, String
  index 1, [:a]
  query :nested, ->(value : String) do
    where(Prostore::Q.any(Prostore::Q.eq(:a, value), Prostore::Q.not(Prostore::Q.all(Prostore::Q.null?(:b), Prostore::Q.eq("c", value)))))
  end
end

describe "index check of named queries" do
  it "covers Q.eq, null checks and nested predicates" do
    expect_raises(Prostore::SchemaError, /:nested: b, c$/m) do
      Prostore::Query::Analyzer.validate_indexes!(QtUnindexed.prostore_schema)
    end
  end
end
