require "./spec_helper"

enum RmKind
  Small
  Big
end

enum RmKindMore
  Small
  Big
  Huge
end

private class RmOwner < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

private class RmThing < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :label, String
  field 3, :kind, RmKind
  field 4, :owner_id, Int64?
  search_index 1, [:label]
end

# A new column with a default and one with a backfill, a renamed column with a
# search index, a wider enum and a foreign key: every step that SQLite needs.
private class RmThingNext < Prostore::Model
  table_name "rm_thing"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :kind, RmKindMore
  field 4, :owner_id, Int64?
  field 5, :size, Int32, default: 7
  field 6, :code, String, backfill: ->(thing : RmThingNext) { RmThingNext.code_for(thing) }
  search_index 1, [:title]
  index 2, [:code]
  foreign_key 1, [:owner_id], references: RmOwner, on_delete: :cascade

  class_property fail_after : Int32? = nil

  def self.code_for(thing) : String
    if left = fail_after
      raise "stopped" if left == 0
      self.fail_after = left - 1
    end
    "#{thing.title}-#{Random.rand(1_000_000)}"
  end
end

private BEFORE = [RmOwner, RmThing] of Prostore::Model.class
private AFTER  = [RmOwner, RmThingNext] of Prostore::Model.class

private def with_things(**options, &)
  RaftCluster.run(**options) do |cluster|
    Prostore.migrate(cluster.follower.conn, BEFORE)
    cluster.follower.use do
      owner = RmOwner.new.tap(&.name = "o")
      owner.save
      RmThing.insert_all(Array.new(30) do |i|
        RmThing.new.tap { |thing| thing.label = "thing #{i}"; thing.kind = RmKind::Big; thing.owner_id = owner.id }
      end)
    end
    cluster.nodes.each(&.conn.wait_until_ready)
    yield cluster
  end
end

describe "Prostore::Raft migrations" do
  it "migrates once if all nodes start at the same time" do
    with_things do |cluster|
      done = Channel(Exception?).new
      cluster.nodes.each do |node|
        spawn do
          # As when an application boots: some find the migration in progress
          loop do
            Prostore.migrate(node.conn, AFTER)
            break done.send(nil)
          rescue Prostore::MigrationError
            sleep 20.milliseconds
          end
        rescue ex
          done.send(ex)
        end
      end
      3.times { done.receive.try { |ex| raise ex } }
      cluster.should_be_equal
      cluster.follower.conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(2)

      cluster.nodes.each do |node|
        node.use do |conn|
          conn.consistent { RmThingNext.search("thing").to_a.size }.should eq(30)
          RmThingNext.all.to_a.all? { |thing| thing.size == 7 && thing.code.starts_with?("thing") }.should be_true
        end
      end
      cluster.follower.use { RmOwner.all.first!.destroy }
      cluster.should_be_equal
      cluster.leader.conn.scalar("SELECT COUNT(*) FROM rm_thing").should eq(0)
    end
  end

  it "is finished by another node" do
    with_things do |cluster|
      first = cluster.leader
      RmThingNext.fail_after = 10
      begin
        expect_raises(Exception, "stopped") { Prostore.migrate(first.conn, AFTER) }
      ensure
        RmThingNext.fail_after = nil
      end
      first.stop
      other = cluster.follower
      Prostore.migrate(other.conn, AFTER)
      other.use { RmThingNext.where(size: 7).count.should eq(30) }
      first.start
      Prostore.migrate(first.conn, AFTER)
      cluster.should_be_equal
    end
  end

  it "can drop tables that others refer to" do
    with_things do |cluster|
      conn = cluster.follower.conn
      conn.exec("CREATE TABLE child (id INTEGER PRIMARY KEY, owner INTEGER REFERENCES rm_owner (id) ON DELETE SET NULL)")
      conn.exec("INSERT INTO child (owner) SELECT id FROM rm_owner")
      # SQLite deletes the rows first, which changes the other table
      conn.exec("DROP TABLE rm_owner")
      conn.scalar("SELECT COUNT(*) FROM child WHERE owner IS NULL").should eq(1)
      cluster.should_be_equal
    end
  end

  it "hides its own table" do
    with_things do |cluster|
      conn = cluster.follower.conn
      conn.adapter.introspect_table_names.should_not contain("__prostore_raft")
    end
  end
end
