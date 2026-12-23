require "./spec_helper"

# Foreign keys that were changed outside of prostore (ADR-0010).

private LONG_NAME = "fd_a_very_long_foreign_key_name_that_postgresql_will_cut_after_63_bytes"

private class FdParent < Prostore::Model
  table_name "fd_parent"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :code, String
  index 1, [:code], unique: true
end

private class FdChild < Prostore::Model
  table_name "fd_child"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :parent_id, Int64
  field 3, :parent_code, String?
  foreign_key 1, [:parent_id], references: FdParent, on_delete: :cascade
  foreign_key 2, [:parent_code], references: FdParent, references_fields: [:code],
    name: "fd_a_very_long_foreign_key_name_that_postgresql_will_cut_after_63_bytes"
end

private class FdChildWithout < Prostore::Model
  table_name "fd_child"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :parent_id, Int64
  field 3, :parent_code, String?
  reserved_foreign_key 1
  foreign_key 2, [:parent_code], references: FdParent, references_fields: [:code],
    name: "fd_a_very_long_foreign_key_name_that_postgresql_will_cut_after_63_bytes"
end

private def fd_migrate(conn, child : Prostore::Model.class = FdChild)
  Prostore.migrate(conn, [FdParent, child] of Prostore::Model.class)
end

private def fd_keys(conn)
  conn.adapter.introspect_table("fd_child").foreign_keys
    .map { |fk| {fk.columns, fk.references_table, fk.references_columns, fk.on_delete} }
    .sort_by!(&.first.first)
end

private def fd_migrations(conn) : Int64
  conn.scalar("SELECT COUNT(*) FROM prostore_migration").as(Int64)
end

# Replace the foreign key on parent_id; nil only drops it.
private def fd_replace(backend, conn, clause : String?) : Nil
  if backend.name == "postgres"
    name = conn.adapter.introspect_table("fd_child").foreign_keys.find!(&.columns.==(["parent_id"])).name
    conn.exec(%(ALTER TABLE fd_child DROP CONSTRAINT "#{name}"))
    conn.exec(%(ALTER TABLE fd_child ADD CONSTRAINT "#{name}" #{clause})) if clause
  else
    # On one connection: another one may still know the old tables.
    conn.with_connection do |db|
      db.exec("CREATE TABLE fd_new (id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, parent_id INTEGER NOT NULL, " \
              "parent_code TEXT, FOREIGN KEY (parent_code) REFERENCES fd_parent (code)#{", #{clause}" if clause})")
      db.exec("INSERT INTO fd_new SELECT id, parent_id, parent_code FROM fd_child")
      db.exec("DROP TABLE fd_child")
      db.exec("ALTER TABLE fd_new RENAME TO fd_child")
    end
  end
end

private FD_EXPECTED = [
  {["parent_code"], "fd_parent", ["code"], :no_action},
  {["parent_id"], "fd_parent", ["id"], :cascade},
]

BACKENDS.each do |backend|
  describe "#{backend.name}: foreign key drift" do
    it "finds nothing to do without drift" do
      backend.with_connection do |conn|
        3.times { fd_migrate(conn) }
        fd_migrations(conn).should eq(1)
        fd_keys(conn).should eq(FD_EXPECTED)
      end
    end

    it "creates a dropped foreign key again and keeps the rows" do
      backend.with_connection do |conn|
        fd_migrate(conn)
        backend.exec(conn, "INSERT INTO fd_parent (code) VALUES (?)", "p")
        conn.exec("INSERT INTO fd_child (parent_id) VALUES (1)")
        fd_replace(backend, conn, nil)
        fd_keys(conn).size.should eq(1)

        2.times { fd_migrate(conn) }
        fd_migrations(conn).should eq(2)
        fd_keys(conn).should eq(FD_EXPECTED)
        conn.scalar("SELECT COUNT(*) FROM fd_child").should eq(1)
        expect_raises(Exception) { conn.exec("INSERT INTO fd_child (parent_id) VALUES (99)") }
      end
    end

    it "raises if a foreign key was changed" do
      backend.with_connection do |conn|
        fd_migrate(conn)
        fd_replace(backend, conn, "FOREIGN KEY (parent_id) REFERENCES fd_parent (id) ON DELETE SET NULL")
        expect_raises(Prostore::DriftError, /fd_child.*changed externally.*on delete set_null/) { fd_migrate(conn) }
      end
    end

    it "does not create a foreign key that the model removes" do
      backend.with_connection do |conn|
        fd_migrate(conn)
        fd_replace(backend, conn, nil)
        # Creating it again would fail.
        conn.exec("INSERT INTO fd_child (parent_id) VALUES (99)") if backend.name == "postgres"
        2.times { fd_migrate(conn, FdChildWithout) }
        fd_keys(conn).size.should eq(1)
        fd_migrations(conn).should eq(2)
      end
    end

    it "follows columns that are renamed back" do
      backend.with_connection do |conn|
        fd_migrate(conn)
        conn.exec("ALTER TABLE fd_child RENAME COLUMN parent_id TO other_id")
        conn.exec("ALTER TABLE fd_parent RENAME COLUMN code TO other_code")
        2.times { fd_migrate(conn) }
        fd_keys(conn).should eq(FD_EXPECTED)
        fd_migrations(conn).should eq(2)
      end
    end

    it "tolerates bookkeeping with an outdated column name" do
      backend.with_connection do |conn|
        fd_migrate(conn)
        backend.exec(conn, "UPDATE prostore_schema SET fk_columns = ? WHERE kind = 'foreign_key' AND tag = 1", %(["old_id"]))
        fd_migrate(conn)
        fd_migrations(conn).should eq(1)
        fd_keys(conn).should eq(FD_EXPECTED)
      end
    end

    # SQLite cannot add or rename a foreign key of an existing table.
    next unless backend.name == "postgres"

    it "ignores additional foreign keys" do
      backend.with_connection do |conn|
        fd_migrate(conn)
        conn.exec("ALTER TABLE fd_child ADD FOREIGN KEY (id) REFERENCES fd_parent (id)")
        fd_migrate(conn)
        fd_migrations(conn).should eq(1)
        fd_keys(conn).size.should eq(3)
      end
    end

    it "restores the name of a renamed foreign key" do
      backend.with_connection do |conn|
        fd_migrate(conn)
        names = -> { conn.adapter.introspect_table("fd_child").foreign_keys.map(&.name).sort! }
        before = names.call
        long = Prostore::Schema::Identifier.shorten(LONG_NAME)
        before.should contain(long)
        short = before.find!(&.!=(long))
        conn.exec(%(ALTER TABLE fd_child RENAME CONSTRAINT "#{short}" TO renamed))
        2.times { fd_migrate(conn) }
        names.call.should eq(before)
        fd_migrations(conn).should eq(2)
      end
    end

    it "accepts a long name that an older version did not shorten" do
      backend.with_connection do |conn|
        fd_migrate(conn)
        long = Prostore::Schema::Identifier.shorten(LONG_NAME)
        conn.exec(%(ALTER TABLE fd_child RENAME CONSTRAINT "#{long}" TO "#{LONG_NAME}"))
        backend.exec(conn, "UPDATE prostore_schema SET current_name = ? WHERE kind = 'foreign_key' AND tag = 2", LONG_NAME)
        fd_migrate(conn)
        fd_migrations(conn).should eq(1)
      end
    end
  end
end
