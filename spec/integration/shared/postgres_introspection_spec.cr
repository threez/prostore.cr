require "./spec_helper"

# PostgreSQL only: schemas, mixed-case names, composite foreign keys and
# constraint names left by older versions.

enum PiState
  Open
  Closed
end

enum PiStateWide
  Open
  Closed
  Archived
end

private class PiItem < Prostore::Model
  table_name "pi_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  index 1, [:name]
end

private class PiItemWide < Prostore::Model
  table_name "pi_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :note, String?
  index 1, [:name]
end

private class PiMixed < Prostore::Model
  table_name "PiMixed"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :userName, String
end

private class PiMixedWide < Prostore::Model
  table_name "PiMixed"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :userName, String
  field 3, :state, PiState, default: PiState::Open, backfill: PiState::Closed
end

private class PiMember < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :tenant_id, Int64
  field 3, :user_id, Int64
  index 1, [:tenant_id, :user_id], unique: true
end

private class PiOrder < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :buyer_id, Int64
  field 3, :shop_id, Int64
  foreign_key 1, [:shop_id, :buyer_id], references: PiMember,
    references_fields: [:tenant_id, :user_id], on_delete: :cascade
end

private class PiEnum < Prostore::Model
  table_name "pi_enum"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :state, PiState
end

private class PiEnumWide < Prostore::Model
  table_name "pi_enum"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :state, PiStateWide
end

private class PiFkBefore < Prostore::Model
  table_name "pi_child"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :item_id, Int64?
end

private class PiFkAfter < Prostore::Model
  table_name "pi_child"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :item_id, Int64?
  foreign_key 1, [:item_id], references: PiItem, name: "pi_shared_name"
end

private def pi_migrate(conn, *models)
  Prostore::Migration::Runner.migrate(conn, models.to_a.map(&.as(Prostore::Model.class)))
end

# A single connection, so that `SET search_path` applies to everything.
private def with_schemas(backend, &)
  separator = backend.url.includes?('?') ? '&' : '?'
  conn = Prostore::Connection.open("#{backend.url}#{separator}max_pool_size=1&initial_pool_size=1")
  previous = Prostore.default_connection?
  begin
    backend.reset_state(conn)
    %w[pi_one pi_two].each do |schema|
      conn.exec("DROP SCHEMA IF EXISTS #{schema} CASCADE")
      conn.exec("CREATE SCHEMA #{schema}")
    end
    Prostore.default_connection = conn
    yield conn
  ensure
    conn.exec("SET search_path TO public")
    %w[pi_one pi_two].each { |schema| conn.exec("DROP SCHEMA IF EXISTS #{schema} CASCADE") }
    Prostore.default_connection = previous
    conn.close
  end
end

BACKENDS.select(&.name.==("postgres")).each do |backend|
  describe "postgres: schemas" do
    it "keeps the same models in two schemas apart" do
      with_schemas(backend) do |conn|
        conn.exec("SET search_path TO pi_one, public")
        2.times { pi_migrate(conn, PiItem) }
        conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(1)

        conn.exec("SET search_path TO pi_two, public")
        2.times { pi_migrate(conn, PiItemWide) }
        conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(1)
        live = conn.adapter.introspect_table("pi_item")
        live.columns.map(&.name).should eq(["id", "name", "note"])
        live.indexes.size.should eq(1)

        conn.exec("SET search_path TO pi_one, public")
        conn.adapter.introspect_table("pi_item").columns.map(&.name).should eq(["id", "name"])
        pi_migrate(conn, PiItemWide)
        conn.adapter.introspect_table("pi_item").columns.map(&.name).should eq(["id", "name", "note"])
        conn.adapter.introspect_table_names.should contain("pi_item")
      end
    end
  end

  describe "postgres: names" do
    it "migrates a mixed-case table" do
      backend.with_connection do |conn|
        2.times { pi_migrate(conn, PiMixed) }
        row = PiMixed.new
        row.userName = "x"
        row.save
        pi_migrate(conn, PiMixedWide)
        PiMixedWide.all.first!.state.should eq(PiState::Closed)

        conn.with_connection do |db_conn|
          Prostore::Steps::Executor.execute(conn.adapter, db_conn,
            Prostore::Steps::Kind::ResetSequence.new("PiMixed", "id"))
        end
      end
    end

    it "adds a foreign key although another table has one with the same name" do
      backend.with_connection do |conn|
        pi_migrate(conn, PiItem, PiFkBefore)
        conn.exec("CREATE TABLE other (item_id BIGINT CONSTRAINT pi_shared_name REFERENCES pi_item (id))")
        pi_migrate(conn, PiItem, PiFkAfter)
        conn.adapter.introspect_table("pi_child").foreign_keys.map(&.name).should eq(["pi_shared_name"])
      end
    end
  end

  describe "postgres: constraints" do
    it "reports composite foreign keys in order" do
      backend.with_connection do |conn|
        pi_migrate(conn, PiMember, PiOrder)
        fks = conn.adapter.introspect_table("pi_order").foreign_keys
        fks.size.should eq(1)
        fks.first.columns.should eq(["shop_id", "buyer_id"])
        fks.first.references_table.should eq("pi_member")
        fks.first.references_columns.should eq(["tenant_id", "user_id"])
        fks.first.on_delete.should eq(:cascade)
        fks.first.on_update.should eq(:no_action)
      end
    end

    it "widens an enum whose CHECK still has the name of a renamed column" do
      backend.with_connection do |conn|
        pi_migrate(conn, PiEnum)
        # What versions before 0.7 left behind after a rename.
        conn.exec("ALTER TABLE pi_enum RENAME CONSTRAINT pi_enum_state_enum_chk TO pi_enum_old_state_enum_chk")
        conn.exec("ALTER TABLE pi_enum ADD CONSTRAINT by_hand CHECK (state <> 'x')")
        pi_migrate(conn, PiEnumWide)
        conn.exec("INSERT INTO pi_enum (state) VALUES ('Archived')")
        expect_raises(Exception, /pi_enum_state_enum_chk/) { conn.exec("INSERT INTO pi_enum (state) VALUES ('y')") }
        expect_raises(Exception, /by_hand/) { conn.exec("INSERT INTO pi_enum (state) VALUES ('x')") }
      end
    end
  end
end
