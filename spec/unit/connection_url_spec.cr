require "../spec_helper"
require "file_utils"

describe "Prostore::Connection.absolute_sqlite_url" do
  it "makes a relative file path absolute and keeps the query" do
    url = Prostore::Connection.absolute_sqlite_url("sqlite3://app.db?journal_mode=wal&synchronous=normal")
    url.should eq("sqlite3://#{URI.encode_path(File.expand_path("app.db"))}?journal_mode=wal&synchronous=normal")
    url.should start_with("sqlite3:///")
  end

  it "resolves ./ and ../ segments" do
    Prostore::Connection.absolute_sqlite_url("sqlite3://./data/x.db").should eq("sqlite3://#{URI.encode_path(File.expand_path("data/x.db"))}")
  end

  it "leaves absolute paths, in-memory databases and other schemes alone" do
    [
      "sqlite3:///var/db/app.db",
      "sqlite3:///var/db/app.db?journal_mode=wal",
      "sqlite3::memory:",
      "sqlite3::memory:?max_pool_size=1",
      "sqlite3://%3Amemory%3A",
      "postgres://user:pass@host/db",
    ].each { |url| Prostore::Connection.absolute_sqlite_url(url).should eq(url) }
  end

  it "names the file crystal-sqlite3 would have opened, whatever characters it has" do
    # crystal-sqlite3 reads the file name as hostname + path, www-form decoded.
    driver_name = ->(url : String) do
      uri = URI.parse(url)
      URI.decode_www_form((uri.hostname || "") + uri.path)
    end
    Dir.cd(Dir.tempdir) do
      ["a%20b.db", "sub/dir/x.db", "a%2Bb.db", "100%25.db", "q%3Fx%23y.db"].each do |name|
        input = "sqlite3://#{name}?journal_mode=wal"
        rewritten = Prostore::Connection.absolute_sqlite_url(input)
        driver_name.call(rewritten).should eq(File.expand_path(driver_name.call(input))), name
        rewritten.should end_with("?journal_mode=wal")
      end
    end
  end

  it "still opens the database after the working directory changed" do
    dir = File.join(Dir.tempdir, "prostore-abs-#{Random::Secure.hex(4)}")
    Dir.mkdir_p(dir)
    begin
      conn = Dir.cd(dir) { Prostore::Connection.open("sqlite3://rel.db") }
      begin
        # the pool opens its next connection from another directory
        conn.db.using_connection do |first|
          conn.db.using_connection do |second|
            second.scalar("SELECT 1").should eq(1)
            first.scalar("SELECT 1").should eq(1)
          end
        end
        File.exists?(File.join(File.realpath(dir), "rel.db")).should be_true
      ensure
        conn.close
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
