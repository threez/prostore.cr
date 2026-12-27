require "./spec_helper"

# A field whose default the database computes, added to a table with rows.

enum AddedState
  Open
  Done
end

private class AddedOwner < Prostore::Model
  table_name "added_owner"
  field 1, :id, Int64, primary: true, auto_increment: true
end

private class AddedBefore < Prostore::Model
  table_name "added_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :owner_id, Int64
  index 1, [:name]
  foreign_key 1, [:owner_id], references: AddedOwner, on_delete: :cascade
end

private class AddedAfter < Prostore::Model
  table_name "added_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :owner_id, Int64
  field 4, :created_at, Time, default: :CURRENT_TIMESTAMP
  field 5, :seen_at, Time?, default: :CURRENT_TIMESTAMP
  field 6, :code, String, default: SQL.expr("lower('ABC')")
  field 7, :state, AddedState, default: SQL.expr("'D' || 'one'")
  index 1, [:name]
  foreign_key 1, [:owner_id], references: AddedOwner, on_delete: :cascade
end

BACKENDS.each do |backend|
  describe "#{backend.name}: adding fields with a computed default" do
    it "fills the rows that exist, and sets the default for new ones" do
      backend.with_connection do |conn|
        Prostore.migrate(conn, [AddedOwner, AddedBefore] of Prostore::Model.class)
        backend.exec(conn, "INSERT INTO added_owner (id) VALUES (1)")
        backend.exec(conn, "INSERT INTO added_item (name, owner_id) VALUES ('old', 1)")

        models = [AddedOwner, AddedAfter] of Prostore::Model.class
        Prostore.migrate(conn, models)
        backend.exec(conn, "INSERT INTO added_item (name, owner_id) VALUES ('new', 1)")

        items = AddedAfter.all.order_by(:id).to_a
        items.map(&.name).should eq(["old", "new"])
        items.each do |item|
          item.created_at.should be_close(Time.utc, 1.minute)
          item.seen_at.not_nil!.should be_close(Time.utc, 1.minute)
          item.code.should eq("abc")
          item.state.should eq(AddedState::Done)
        end
        conn.adapter.introspect_table("added_item").columns.find!(&.name.==("created_at")).nullable.should be_false
        rows = Prostore::Drift::SchemaTable.all(conn.adapter, conn.db)
        Prostore::Drift::Detector.detect(conn.adapter, conn.db, rows).ops.should be_empty
      end
    end
  end
end
