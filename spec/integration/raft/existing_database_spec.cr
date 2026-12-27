require "./spec_helper"

private class RxOwner < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  search_index 1, [:name]
end

private class RxThing < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :owner_id, Int64
  field 3, :price, BigDecimal
  foreign_key 1, [:owner_id], references: RxOwner, on_delete: :cascade
end

private MODELS = [RxOwner, RxThing] of Prostore::Model.class

private def add_owner(name) : RxOwner
  RxOwner.new.tap { |owner| owner.name = name; owner.save }
end

# A cluster whose nodes started with backups of a database that was used
# without raft before. Follows the steps in the README.
private def with_moved_database(**options, &)
  single = File.tempname("single", ".db")
  backup = "#{single}.backup"
  begin
    conn = Prostore.setup("sqlite3://#{single}?journal_mode=wal", MODELS)
    begin
      owners = Array.new(20) { |i| add_owner("owner #{i}") }
      owners.each { |owner| RxThing.new.tap { |thing| thing.owner_id = owner.id; thing.price = BigDecimal.new("1.50"); thing.save } }
      owners.last.destroy
      Prostore::Backup.run(conn, backup)
    ensure
      Prostore.default_connection = nil
      conn.close
    end

    RaftCluster.run(**options) do |cluster|
      cluster.nodes.each(&.stop)
      cluster.nodes.each do |node|
        node.delete_database
        node.delete_log
        File.copy(backup, node.path)
      end
      cluster.nodes.each(&.start)
      cluster.nodes.each(&.conn.wait_until_ready)
      yield cluster
    end
  ensure
    Dir.glob("#{single}*") { |file| File.delete(file) }
  end
end

describe "Prostore::Raft with an existing database" do
  it "goes on with the data of a single instance" do
    with_moved_database do |cluster|
      cluster.nodes.each { |node| Prostore.migrate(node.conn, MODELS) }
      cluster.leader.conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(1)
      cluster.follower.use do
        RxOwner.all.count.should eq(19)
        # The id of the deleted row is not used again
        add_owner("newcomer").id.should eq(21)
        RxOwner.where(name: "owner 0").first!.destroy
      end
      cluster.should_be_equal
      cluster.nodes.each &.use do
        RxOwner.search("newcomer").to_a.size.should eq(1)
        RxThing.all.count.should eq(18)
      end
    end
  end

  it "replaces a node with a backup of another one" do
    with_moved_database do |cluster|
      cluster.leader.use { 3.times { |i| add_owner("new #{i}") } }
      node = cluster.follower
      node.stop
      node.delete_database
      node.delete_log
      Prostore::Backup.run(cluster.leader.conn, node.path)
      cluster.leader.use { add_owner("later") }
      node.start
      node.use { add_owner("from the new node") }
      cluster.should_be_equal
      node.use { RxOwner.all.count.should eq(24) }
    end
  end

  it "does not accept an empty node before the first snapshot" do
    with_moved_database do |cluster|
      cluster.leader.use { add_owner("new") }
      node = cluster.follower
      node.stop
      node.delete_database
      node.delete_log
      node.start
      RaftCluster.wait("the node to stop") { !node.conn.node.running? }
      node.conn.node.error.to_s.should contain("different database")
    end
  end

  it "accepts an empty node after a snapshot" do
    with_moved_database(snapshot_threshold: 5) do |cluster|
      cluster.leader.use { 20.times { |i| add_owner("new #{i}") } }
      node = cluster.follower
      node.stop
      node.delete_database
      node.delete_log
      node.start
      cluster.should_be_equal
      node.use { RxOwner.all.count.should eq(39) }
    end
  end

  it "can go back to a single instance, and to a cluster again" do
    with_moved_database do |cluster|
      cluster.follower.use { add_owner("in the cluster") }
      cluster.should_be_equal
      cluster.nodes.each(&.stop)

      file = cluster.nodes.first.path
      conn = Prostore.setup("sqlite3://#{file}?journal_mode=wal", MODELS)
      begin
        conn.exec("DROP TABLE __prostore_raft")
        add_owner("alone").id.should eq(22)
      ensure
        Prostore.default_connection = nil
        conn.close
      end

      cluster.nodes[1..].each { |node| node.delete_database; File.copy(file, node.path) }
      cluster.nodes.each(&.delete_log)
      cluster.nodes.each(&.start)
      cluster.follower.use { add_owner("together") }
      cluster.should_be_equal
      cluster.follower.use { RxOwner.all.count.should eq(22) }
    end
  end
end
