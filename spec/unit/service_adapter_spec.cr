require "../spec_helper"
require "file_utils"

private class SvcNote < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :body, String
end

describe "Connection.open(adapter:)" do
  it "uses the SQLite service adapter: ids from the exec result, no PRAGMA, no introspection" do
    dir = File.tempname("prostore_svc", "")
    Dir.mkdir(dir)
    begin
      url = "sqlite3://#{dir}/app.db"
      Prostore.migrate(url, [SvcNote] of Prostore::Model.class)
      conn = Prostore::Connection.open(url + "?max_pool_size=2", adapter: :sqlite_service)
      begin
        conn.adapter.should be_a(Prostore::Adapter::SQLite::ServiceAdapter)
        Prostore.default_connection = conn
        a = SvcNote.new
        a.body = "one"
        a.save
        b = SvcNote.new
        b.body = "two"
        b.save
        a.id.should eq 1
        b.id.should eq 2
        SvcNote.find(2_i64).body.should eq "two"
        expect_raises(Prostore::Error, /not available through the SQLite service/) { conn.adapter.introspect_table_names }
        expect_raises(Prostore::Error, /not available through the SQLite service/) { conn.adapter.backup("/x") }
      ensure
        Prostore.default_connection = nil
        conn.close
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "rejects an unknown adapter name" do
    expect_raises(Prostore::Error, /Unknown adapter/) { Prostore::Connection.open("sqlite3::memory:", adapter: :mysql) }
  end
end
