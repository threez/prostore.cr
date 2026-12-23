require "./spec_helper"

# SQLite table rebuilds must keep rows in tables that reference the rebuilt one.

enum RebuildKind
  A
  B
end

enum RebuildKindWide
  A
  B
  C
end

private class RebuildParent < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :kind, RebuildKind
  field 3, :peer_id, Int64?
end

private class RebuildParentWide < Prostore::Model
  table_name "rebuild_parent"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :kind, RebuildKindWide
  field 3, :peer_id, Int64?
end

private class RebuildParentNotNull < Prostore::Model
  table_name "rebuild_parent"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :kind, RebuildKind
  field 3, :peer_id, Int64?
  field 4, :label, String, default: "new", backfill: "old"
end

private class RebuildPeer < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
end

private class RebuildParentFk < Prostore::Model
  table_name "rebuild_parent"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :kind, RebuildKind
  field 3, :peer_id, Int64?
  foreign_key 1, [:peer_id], references: RebuildPeer
end

private class RebuildParentFkDropped < Prostore::Model
  table_name "rebuild_parent"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :kind, RebuildKind
  field 3, :peer_id, Int64?
  reserved_foreign_key 1
end

private class RebuildChild < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :parent_id, Int64
  foreign_key 1, [:parent_id], references: RebuildParent, on_delete: :cascade
end

private def rebuild_migrate(conn, *models)
  list = [] of Prostore::Model.class
  models.each { |model| list << model }
  Prostore::Migration::Runner.migrate(conn, list)
end

private def rebuild_seed(conn, peer_id : Int64? = nil)
  parent = RebuildParent.new
  parent.kind = RebuildKind::A
  parent.peer_id = peer_id
  parent.save
  child = RebuildChild.new
  child.parent_id = parent.id
  child.save
end

private def rebuild_expect_intact(conn)
  RebuildChild.all.count.should eq(1)
  conn.scalar("PRAGMA foreign_keys").should eq(1)
  # The child still references the rebuilt table.
  expect_raises(SQLite3::Exception, /FOREIGN KEY/) do
    conn.exec("INSERT INTO rebuild_child (parent_id) VALUES (999)")
  end
end

describe "SQLite rebuild of a table with cascade children" do
  it "keeps child rows when an enum member is added" do
    with_sqlite_connection do |conn|
      rebuild_migrate(conn, RebuildParent, RebuildChild)
      rebuild_seed(conn)
      rebuild_migrate(conn, RebuildParentWide, RebuildChild)
      rebuild_expect_intact(conn)
    end
  end

  it "keeps child rows when NOT NULL is applied" do
    with_sqlite_connection do |conn|
      rebuild_migrate(conn, RebuildParent, RebuildChild)
      rebuild_seed(conn)
      rebuild_migrate(conn, RebuildParentNotNull, RebuildChild)
      rebuild_expect_intact(conn)
      RebuildParentNotNull.all.first!.label.should eq("old")
    end
  end

  it "keeps child rows when a foreign key is added and dropped" do
    with_sqlite_connection do |conn|
      rebuild_migrate(conn, RebuildPeer, RebuildParent, RebuildChild)
      rebuild_seed(conn)
      rebuild_migrate(conn, RebuildPeer, RebuildParentFk, RebuildChild)
      rebuild_expect_intact(conn)
      rebuild_migrate(conn, RebuildPeer, RebuildParentFkDropped, RebuildChild)
      rebuild_expect_intact(conn)
    end
  end

  it "rolls back and restores enforcement when a new foreign key is violated" do
    with_sqlite_connection do |conn|
      rebuild_migrate(conn, RebuildPeer, RebuildParent, RebuildChild)
      rebuild_seed(conn, peer_id: 42_i64)
      expect_raises(Prostore::MigrationError, /foreign-key violation/) do
        rebuild_migrate(conn, RebuildPeer, RebuildParentFk, RebuildChild)
      end
      rebuild_expect_intact(conn)
      conn.adapter.introspect_table("rebuild_parent").foreign_keys.should be_empty
    end
  end
end

describe "SQLite row ids" do
  it "returns the id of the inserted row with several idle connections" do
    path = File.tempname("prostore", ".db")
    conn = Prostore::Connection.open("sqlite3://#{path}?initial_pool_size=3&max_idle_pool_size=3")
    begin
      Prostore.default_connection = conn
      rebuild_migrate(conn, RebuildPeer, RebuildParent)
      ids = (1..4).map do
        parent = RebuildParent.new
        parent.kind = RebuildKind::A
        parent.save
        parent.id
      end
      ids.should eq([1, 2, 3, 4])
    ensure
      Prostore.default_connection = nil
      conn.close
      File.delete?(path)
    end
  end
end

describe "drift repair of a missing column" do
  it "does not adopt an unrelated unmanaged column" do
    with_sqlite_connection do |conn|
      rebuild_migrate(conn, RebuildPeer, RebuildParent)
      conn.exec("ALTER TABLE rebuild_parent ADD COLUMN legacy BLOB")
      conn.exec("ALTER TABLE rebuild_parent DROP COLUMN peer_id")
      expect_raises(Prostore::DriftError, /missing from the live database/) do
        rebuild_migrate(conn, RebuildPeer, RebuildParent)
      end
      conn.adapter.introspect_table("rebuild_parent").columns.map(&.name).should contain("legacy")
    end
  end
end
