require "./spec_helper"

# update_all, delete_all, insert_all and upsert_all (ADR-0021).

enum BwState
  Open
  InProgress
end

private class BwOwner < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

private class BwItem < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :count, Int64, default: 1
  field 4, :state, BwState, naming: :snake_case, default: BwState::Open
  field 5, :rank, BwState, as: :int, default: BwState::Open
  field 6, :price, BigDecimal?
  field 7, :token, UUID?
  field 8, :tags, Array(String)?
  field 9, :data, JSON::Any?
  field 10, :owner_id, Int64?
  index 1, [:name], unique: true
  index 2, [:owner_id]
  search_index 3, [:name]
  foreign_key 1, [:owner_id], references: BwOwner
end

private class BwSetting < Prostore::Model
  field 1, :key, String, primary: true
  field 2, :value, String
  field 3, :note, String?
end

private class BwUuid < Prostore::Model
  field 1, :id, UUID, primary: true, default: -> { UUID.random }
  field 2, :email, String
  field 3, :name, String
  field 4, :active, Bool, default: true
  index 1, [:email], unique: true
  index 2, [:name], unique: true, where: Prostore::SQL.expr("active")
end

private class BwIdOnly < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
end

private def with_bulk(backend, &)
  backend.with_connection do |conn|
    Prostore.migrate(conn, [BwOwner, BwItem, BwSetting, BwUuid, BwIdOnly] of Prostore::Model.class)
    yield conn
  end
end

private def bw_item(name : String, count : Int64? = nil) : BwItem
  item = BwItem.new
  item.name = name
  item.count = count if count
  item
end

private def bw_setting(key : String, value : String, note : String? = nil) : BwSetting
  setting = BwSetting.new
  setting.key = key
  setting.value = value
  setting.note = note
  setting
end

private def bw_user(email : String, name : String) : BwUuid
  user = BwUuid.new
  user.email = email
  user.name = name
  user
end

private def bw_names : Array(String)
  BwItem.all.order_by(:id).to_a.map(&.name)
end

BACKENDS.each do |backend|
  describe "#{backend.name}: update_all" do
    it "changes the matching rows and converts values" do
      with_bulk(backend) do
        BwItem.insert_all([bw_item("a"), bw_item("b"), bw_item("c")])
        token = UUID.random
        BwItem.where(name: ["a", "b"]).update_all(
          state: BwState::InProgress, rank: BwState::InProgress, price: BigDecimal.new("2.50"),
          token: token, tags: ["x", "y"], data: JSON.parse(%({"k": 1})), count: 7,
        ).should eq(2)

        item = BwItem.where(state: BwState::InProgress, rank: BwState::InProgress).order_by(:id).first!
        item.name.should eq("a")
        item.price.should eq(BigDecimal.new("2.5"))
        item.token.should eq(token)
        item.tags.should eq(["x", "y"])
        item.data.not_nil!["k"].should eq(1)
        BwItem.where(count: 7_i64).count.should eq(2)

        BwItem.all.update_all(price: nil).should eq(3)
        BwItem.where(price: nil).count.should eq(3)
        BwItem.where(name: "none").update_all(count: 0).should eq(0)
      end
    end

    it "accepts SQL.expr" do
      with_bulk(backend) do
        BwItem.insert_all([bw_item("a", 1_i64), bw_item("b", 5_i64)])
        BwItem.where(name: "b").update_all(count: Prostore::SQL.expr("count + 1"), price: BigDecimal.new(3)).should eq(1)
        BwItem.all.order_by(:id).to_a.map(&.count).should eq([1, 6])
      end
    end

    it "respects order, limit, offset, joins and search" do
      with_bulk(backend) do
        owner = BwOwner.new
        owner.name = "o"
        owner.save
        items = %w[one two three four].map { |name| bw_item(name) }
        items[3].owner_id = owner.id
        BwItem.insert_all(items)

        BwItem.where(state: BwState::Open).order_by(:id, desc: true).limit(1).offset(1).update_all(count: 10).should eq(1)
        BwItem.where(count: 10_i64).to_a.map(&.name).should eq(["three"])
        BwItem.all.joins(BwOwner).update_all(count: 20).should eq(1)
        BwItem.where(count: 20_i64).to_a.map(&.name).should eq(["four"])
        BwItem.search("two").where(state: BwState::Open).update_all(count: 30).should eq(1)
        BwItem.where(count: 30_i64).to_a.map(&.name).should eq(["two"])
      end
    end

    it "keeps the search index up to date" do
      with_bulk(backend) do
        BwItem.insert_all([bw_item("apple"), bw_item("pear")])
        BwItem.search("pear").count.should eq(1)
        BwItem.where(name: "apple").update_all(name: "cherry")
        BwItem.search("apple").count.should eq(0)
        BwItem.search("cherry").count.should eq(1)
      end
    end

    it "rejects unknown and missing fields" do
      with_bulk(backend) do
        expect_raises(Prostore::Error, /no field nope/) { BwItem.all.update_all(nope: 1) }
        expect_raises(ArgumentError) { BwItem.all.update_all }
      end
    end
  end

  describe "#{backend.name}: delete_all" do
    it "deletes the matching rows" do
      with_bulk(backend) do |conn|
        BwItem.insert_all(%w[a b c d].map { |name| bw_item(name) })
        BwItem.where(name: "a").delete_all.should eq(1)
        BwItem.all.order_by(:id).limit(1).delete_all.should eq(1)
        bw_names.should eq(["c", "d"])

        conn.transaction do
          BwItem.all.delete_all.should eq(2)
          raise DB::Rollback.new
        end
        bw_names.should eq(["c", "d"])
        BwItem.all.delete_all.should eq(2)
      end
    end
  end

  describe "#{backend.name}: insert_all" do
    it "sets ids and defaults, in several batches" do
      with_bulk(backend) do
        bw_item("first").save
        items = Array.new(700) { |i| bw_item("n#{i}") }
        BwItem.insert_all(items).should be(items)
        items.all?(&.persisted?).should be_true
        items.map(&.id).uniq!.size.should eq(700)
        BwItem.all.count.should eq(701)
        [0, 255, 256, 511, 512, 699].each do |i|
          BwItem.find(items[i].id).name.should eq("n#{i}")
        end
        items.first.count.should eq(1)
        items.first.state.should eq(BwState::Open)

        items.first.name = "changed"
        items.first.save
        BwItem.find(items.first.id).name.should eq("changed")
      end
    end

    it "inserts all or none" do
      with_bulk(backend) do
        items = Array.new(300) { |i| bw_item("n#{i}") } << bw_item("n0")
        expect_raises(Exception) { BwItem.insert_all(items) }
        BwItem.all.count.should eq(0)
        items.any?(&.persisted?).should be_false
      end
    end

    it "handles other keys, only an id, no records and saved records" do
      with_bulk(backend) do
        users = BwUuid.insert_all([bw_user("a", "a"), bw_user("b", "b")])
        BwUuid.find(users[1].id).email.should eq("b")
        BwIdOnly.insert_all([BwIdOnly.new, BwIdOnly.new]).map(&.id).should eq([1, 2])
        BwItem.insert_all([] of BwItem).should be_empty
        expect_raises(Prostore::Error, /already saved/) { BwUuid.insert_all(users) }
      end
    end
  end

  describe "#{backend.name}: upsert_all" do
    it "inserts new rows and updates existing ones" do
      with_bulk(backend) do
        bw_setting("a", "1", "keep").save
        BwSetting.upsert_all([bw_setting("a", "2"), bw_setting("b", "3")], on: :key, update: [:value]).should eq(2)
        BwSetting.find("a").value.should eq("2")
        BwSetting.find("a").note.should eq("keep")
        BwSetting.find("b").value.should eq("3")

        BwSetting.upsert_all([bw_setting("a", "4")], on: :key)
        BwSetting.find("a").value.should eq("4")
        BwSetting.find("a").note.should be_nil

        none = [] of Symbol
        BwSetting.upsert_all([bw_setting("a", "5"), bw_setting("c", "6")], on: [:key], update: none).should eq(1)
        BwSetting.find("a").value.should eq("4")
        BwSetting.find("c").value.should eq("6")
      end
    end

    it "uses a unique index and keeps the primary key" do
      with_bulk(backend) do
        user = bw_user("a", "old").save
        BwUuid.upsert_all([bw_user("a", "new")], on: :email).should eq(1)
        BwUuid.all.count.should eq(1)
        BwUuid.find(user.id).name.should eq("new")

        item = bw_item("x", 1_i64).save
        BwItem.upsert_all([bw_item("x", 9_i64), bw_item("y")], on: :name).should eq(2)
        BwItem.find(item.id).count.should eq(9)
        BwItem.search("y").count.should eq(1)
      end
    end

    it "rejects calls that cannot work" do
      with_bulk(backend) do
        expect_raises(Prostore::Error, /unique index/) { BwSetting.upsert_all([bw_setting("a", "1")], on: :value) }
        # The unique index on name covers only some rows.
        expect_raises(Prostore::Error, /unique index/) { BwUuid.upsert_all([bw_user("a", "a")], on: :name) }
        expect_raises(Prostore::Error, /id is not a field that is inserted/) { BwItem.upsert_all([bw_item("a")], on: :id) }
        expect_raises(Prostore::Error, /two records have the same key/) do
          BwSetting.upsert_all([bw_setting("a", "1"), bw_setting("a", "2")], on: :key)
        end
        bw_setting("a", "1").save
        partial = BwSetting.all.select(:key).to_a
        expect_raises(Prostore::Error, /loaded with `select`/) { BwSetting.upsert_all(partial, on: :key) }
      end
    end
  end
end
