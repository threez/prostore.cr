require "./spec_helper"
require "file_utils"

# The arguments and environment given to `pg_dump`, recorded by a fake one. No
# server is needed.

private def record_pg_dump(url : String, &)
  dir = File.tempname("prostore", "pg_dump")
  Dir.mkdir_p(dir)
  File.write("#{dir}/pg_dump", <<-SH)
    #!/bin/sh
    echo "args=$*" > "#{dir}/out"
    echo "password=${PGPASSWORD-unset}" >> "#{dir}/out"
    echo "ssl=${PGSSLMODE-unset} ${PGSSLROOTCERT-unset}" >> "#{dir}/out"
    SH
  File.chmod("#{dir}/pg_dump", 0o755)
  path = ENV["PATH"]
  password = ENV.delete("PGPASSWORD")
  db = DB.open("sqlite3::memory:")
  begin
    ENV["PATH"] = "#{dir}:#{path}"
    Prostore::Adapter::Postgres::Adapter.new(db, url).backup("/tmp/x.sql")
    yield File.read_lines("#{dir}/out")
  ensure
    ENV["PATH"] = path
    ENV["PGPASSWORD"] = password if password
    db.close
    FileUtils.rm_rf(dir)
  end
end

describe "pg_dump options" do
  it "leaves the password to .pgpass if the URL has none" do
    record_pg_dump("postgres://me@db.test:5433/app") do |lines|
      lines[0].should eq("args=-Fp -f /tmp/x.sql -h db.test -p 5433 -U me app")
      lines[1].should eq("password=unset")
      lines[2].should eq("ssl=unset unset")
    end
  end

  it "passes password and TLS options, but not as arguments" do
    record_pg_dump("postgres://me:s3cret@db.test/app?sslmode=verify-full&sslrootcert=/ca.pem&max_pool_size=5") do |lines|
      lines[0].should eq("args=-Fp -f /tmp/x.sql -h db.test -U me app")
      lines[1].should eq("password=s3cret")
      lines[2].should eq("ssl=verify-full /ca.pem")
    end
  end

  it "accepts host and port as URL options" do
    record_pg_dump("postgres:///app?host=/var/run/postgresql&port=5433") do |lines|
      lines[0].should eq("args=-Fp -f /tmp/x.sql -h /var/run/postgresql -p 5433 app")
    end
  end
end
