require "./spec_helper"

private class FeItem < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  search_index 1, [:name]
end

private class FeTag < Prostore::Model
  field 1, :key, UUID, primary: true
  field 2, :item_id, Int64
  field 3, :label, String
  foreign_key 1, [:item_id], references: FeItem, on_delete: :cascade
end

private class FeKeyless < Prostore::Model
  field 1, :name, String
end

private def fe_items(backend, count : Int32, &)
  backend.with_connection do |conn|
    Prostore.migrate(conn, [FeItem, FeTag, FeKeyless] of Prostore::Model.class)
    items = Array.new(count) do |i|
      item = FeItem.new
      item.name = i.even? ? "even" : "odd"
      item
    end
    yield conn, FeItem.insert_all(items)
  end
end

private def fe_tag(item : FeItem, label : String) : FeTag
  tag = FeTag.new
  tag.key = UUID.random
  tag.item_id = item.id
  tag.label = label
  tag.save
end

private def fe_ids(query, batch_size) : Array(Int64)
  ids = [] of Int64
  query.find_each(batch_size) { |item| ids << item.id.as(Int64) }
  ids
end

BACKENDS.each do |backend|
  describe "#{backend.name}: find_each" do
    it "yields every row once, in the order of the key" do
      fe_items(backend, 7) do |_, items|
        ids = items.map(&.id.as(Int64))
        [1, 2, 3, 6, 7, 8].each { |size| fe_ids(FeItem.all, size).should eq(ids) }
        fe_ids(FeItem.where(name: "odd"), 2).should eq([ids[1], ids[3], ids[5]])
        fe_ids(FeItem.search("even"), 3).should eq([ids[0], ids[2], ids[4], ids[6]])
        fe_ids(FeItem.where(name: "none"), 2).should be_empty
      end
    end

    it "works with keys that are not numbers" do
      fe_items(backend, 1) do |_, items|
        tags = Array.new(7) { |i| fe_tag(items.first, "t#{i}") }
        seen = [] of UUID
        FeTag.all.find_each(batch_size: 3) { |tag| seen << tag.key.as(UUID) }
        seen.size.should eq(7)
        seen.to_set.should eq(tags.map(&.key.as(UUID)).to_set)
      end
    end

    it "allows the block to change and delete rows, also in a transaction" do
      fe_items(backend, 5) do |conn, _|
        FeItem.all.find_each(2) do |item|
          item.name += "!"
          item.save
        end
        FeItem.where(name: "even!").count.should eq(3)

        conn.transaction { FeItem.all.find_each(2, &.destroy) }
        FeItem.all.count.should eq(0)
      end
    end

    it "yields the same rows of a join as each" do
      fe_items(backend, 3) do |_, items|
        items.each_with_index { |item, i| {1, 5, 2}[i].times { |j| fe_tag(item, "t#{j}") } }
        query = FeItem.all.joins(FeTag)
        expected = query.to_a.map(&.id.as(Int64)).sort!
        expected.size.should eq(8)
        (1..9).each { |size| fe_ids(query, size).should eq(expected) }
      end
    end

    it "reads projections that include the key" do
      fe_items(backend, 3) do |_, items|
        fe_ids(FeItem.all.select(:id), 2).should eq(items.map(&.id))
        expect_raises(Prostore::Error, /add :id to `select`/) { FeItem.all.select(:name).find_each { } }
      end
    end

    it "refuses what it cannot respect" do
      fe_items(backend, 1) do
        [FeItem.all.order_by(:name), FeItem.all.limit(1), FeItem.all.offset(1)].each do |query|
          expect_raises(Prostore::Error, /remove order_by, limit and offset/) { query.find_each { } }
        end
        expect_raises(ArgumentError, /batch_size/) { FeItem.all.find_each(0) { } }
        expect_raises(Prostore::Error, /needs a primary key/) { FeKeyless.all.find_each { } }
      end
    end
  end
end
