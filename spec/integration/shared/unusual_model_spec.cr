require "./spec_helper"

# Models that combine a UUID key, custom table names, foreign keys to them, a
# self reference and fields that are not declared in the order of their tags.

enum UmState
  Open
  Closed
end

enum UmStateWide
  Open
  Closed
  Archived
end

private class UmAccount < Prostore::Model
  table_name "um_accounts"
  field 4, :name, String
  field 1, :key, UUID, primary: true, default: -> { UUID.random }
  field 3, :state, UmState, default: UmState::Open
  field 2, :parent_key, UUID?
  index 2, [:parent_key]
  index 1, [:name], unique: true
  foreign_key 1, [:parent_key], references: UmAccount, on_delete: :set_null
end

private class UmEntry < Prostore::Model
  table_name "um_ledger"
  field 3, :note, String?
  field 2, :account_key, UUID
  field 1, :number, Int32, primary: true, auto_increment: true
  foreign_key 1, [:account_key], references: UmAccount, on_delete: :cascade
end

private class UmAccountNext < Prostore::Model
  table_name "um_accounts"
  field 6, :slug, String, backfill: ->(row : UmAccountNext) { "#{row.title}/#{row.state}" }
  field 3, :state, UmStateWide, default: UmStateWide::Open
  field 5, :rank, Int64, default: 1, backfill: 7
  field 4, :title, String
  field 1, :key, UUID, primary: true, default: -> { UUID.random }
  field 2, :parent_key, UUID?
  index 3, [:slug]
  index 1, [:title], unique: true
  reserved_index 2
  foreign_key 1, [:parent_key], references: UmAccountNext, on_delete: :set_null
end

private class UmEntryNext < Prostore::Model
  table_name "um_ledger"
  reserved 3
  field 4, :account, UUID?
  field 2, :account_key, UUID
  field 1, :number, Int32, primary: true, auto_increment: true
  foreign_key 2, [:account], references: UmAccountNext
  foreign_key 1, [:account_key], references: UmAccountNext, on_delete: :cascade
end

private def um_migrate(conn, *models)
  Prostore.migrate(conn, models.to_a.map(&.as(Prostore::Model.class)))
end

private def um_account(name, parent = nil)
  account = UmAccount.new
  account.name = name
  account.parent_key = parent.try(&.key)
  account.save
end

private def um_entry(account, note)
  entry = UmEntry.new
  entry.account_key = account.key
  entry.note = note
  entry.save
end

BACKENDS.each do |backend|
  describe "#{backend.name}: unusual models" do
    it "saves, changes, joins and deletes" do
      backend.with_connection do |conn|
        um_migrate(conn, UmEntry, UmAccount)
        root = um_account("root")
        child = um_account("child", root)
        entry = um_entry(child, "first")
        entry.number.should eq(1)

        loaded = UmAccount.find(child.key)
        {loaded.name, loaded.parent_key, loaded.state}.should eq({"child", root.key, UmState::Open})
        loaded.state = UmState::Closed
        loaded.save
        UmAccount.where(state: UmState::Closed).to_a.map(&.key).should eq([child.key])
        UmAccount.all.select(:key, :name).order_by(:name).to_a.map(&.name).should eq(["child", "root"])
        UmEntry.all.joins(UmAccount).to_a.map(&.note).should eq(["first"])

        root.destroy
        UmAccount.find(child.key).parent_key.should be_nil
        child.destroy
        UmEntry.all.count.should eq(0)
      end
    end

    it "bulk inserts and upserts" do
      backend.with_connection do |conn|
        um_migrate(conn, UmAccount)
        accounts = ["a", "b"].map { |name| UmAccount.new.tap(&.name = name) }
        UmAccount.insert_all(accounts)
        UmAccount.all.pluck(:key, as: UUID).to_set.should eq(accounts.map(&.key).to_set)

        accounts.first.name = "c"
        UmAccount.upsert_all(accounts, on: :key)
        UmAccount.all.order_by(:name).to_a.map(&.name).should eq(["b", "c"])
      end
    end

    it "migrates with data and keeps every reference" do
      backend.with_connection do |conn|
        um_migrate(conn, UmEntry, UmAccount)
        root = um_account("root")
        child = um_account("child", root)
        um_entry(child, "first")

        2.times { um_migrate(conn, UmEntryNext, UmAccountNext) }
        conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(2)

        account = UmAccountNext.find(child.key)
        {account.title, account.slug, account.rank, account.parent_key}
          .should eq({"child", "child/Open", 7, root.key})
        account.state = UmStateWide::Archived
        account.save
        UmAccountNext.find(child.key).state.archived?.should be_true

        entry = UmEntryNext.find(1)
        {entry.account_key, entry.account}.should eq({child.key, nil})
        entry.account = root.key
        entry.save

        keys = conn.adapter.introspect_table("um_ledger").foreign_keys
        keys.map { |key| {key.columns, key.references_table, key.references_columns, key.on_delete} }.sort_by!(&.first)
          .should eq([{["account"], "um_accounts", ["key"], :no_action}, {["account_key"], "um_accounts", ["key"], :cascade}])
        # Referenced by the entry without on_delete.
        expect_raises(Exception, /foreign key/i) { UmAccountNext.find(root.key).destroy }
        account.destroy
        UmEntryNext.all.count.should eq(0)
        UmAccountNext.find(root.key).destroy
      end
    end
  end
end
