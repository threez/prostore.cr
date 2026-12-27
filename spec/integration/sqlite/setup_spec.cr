require "./spec_helper"

private class SetupModel < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :value, String
end

describe "Prostore.setup (sqlite3::memory:)" do
  it "migrates and connects over the same in-memory database" do
    conn = Prostore.setup(INTEGRATION_SQLITE_URL, [SetupModel] of Prostore::Model.class)
    begin
      # If setup shared the connection, the schema exists on the live connection.
      m = SetupModel.allocate
      m.value = "hello"
      m.save
      SetupModel.find(m.id).value.should eq("hello")
    ensure
      Prostore.default_connection = nil
      conn.close
    end
  end

  it "Prostore.migrate(conn) overload migrates on a pre-opened connection" do
    conn = Prostore::Connection.open(INTEGRATION_SQLITE_URL)
    begin
      Prostore.migrate(conn, [SetupModel] of Prostore::Model.class)
      Prostore.default_connection = conn
      m = SetupModel.allocate
      m.value = "via migrate(conn)"
      m.save
      SetupModel.find(m.id).value.should eq("via migrate(conn)")
    ensure
      Prostore.default_connection = nil
      conn.close
    end
  end
end

private class SetupChanged < Prostore::Model
  table_name "setup_model"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :value, Int64
end

describe "Prostore.setup (SQLite file)" do
  it "closes the connection if the migration fails" do
    path = File.tempname("prostore_setup", ".db")
    url = "sqlite3://#{path}?journal_mode=wal"
    begin
      Prostore.setup(url, [SetupModel] of Prostore::Model.class).close
      File.exists?("#{path}-wal").should be_false
      expect_raises(Prostore::Error) { Prostore.setup(url, [SetupChanged] of Prostore::Model.class) }
      # SQLite deletes this file when the last connection closes.
      File.exists?("#{path}-wal").should be_false
    ensure
      Prostore.default_connection = nil
      {"", "-wal", "-shm"}.each { |suffix| File.delete?("#{path}#{suffix}") }
    end
  end
end
