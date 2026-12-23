require "../../spec_helper"
require "uuid"
require "big"
require "json"
require "file_utils"

# Backend abstraction so the same spec body runs against SQLite (always)
# and PostgreSQL (when `POSTGRES_URL` is set). Each shared spec iterates
# `BACKENDS` and defines a `describe "<backend>:..."` block per backend.
#
# Backend-specific raw SQL in tests goes through `backend.exec` /
# `backend.query_one`, which translates `?` placeholders to the adapter's
# syntax. Avoid hand-writing `$1` / `?` in shared specs.

INTEGRATION_SQLITE_URL = "sqlite3::memory:?max_pool_size=1&initial_pool_size=1&max_idle_pool_size=1"

# A file with a pool of connections, as applications use it. The in-memory
# database has a single connection, which hides mistakes between connections.
INTEGRATION_SQLITE_FILE_URL = "sqlite3://DIRECTORY/spec.db?busy_timeout=5000&synchronous=off&initial_pool_size=3&max_pool_size=5&max_idle_pool_size=5"

class TestBackend
  getter name : String
  getter url : String
  @current_url : String? = nil

  def initialize(@name : String, @url : String)
  end

  # The database of `with_connection`, for a spec that opens it a second time.
  def current_url : String
    @current_url || raise "Only available inside with_connection"
  end

  # Whether several connections can use the database.
  def shared? : Bool
    @url != INTEGRATION_SQLITE_URL
  end

  def with_connection(&)
    if @name == "sqlite file"
      directory = File.tempname("prostore_spec")
      Dir.mkdir(directory)
    end
    @current_url = url = @url.sub("DIRECTORY", directory.to_s)
    conn = Prostore::Connection.open(url)
    begin
      reset_state(conn)
      Prostore.default_connection = conn
      yield conn
    ensure
      Prostore.default_connection = nil
      begin
        conn.close
      rescue ex
        # Tolerate SQLite's deferred constraint exception at close.
        raise ex unless ex.message.try(&.includes?("constraint"))
      end
      directory.try { |path| FileUtils.rm_rf(path) }
    end
  end

  def reset_state(conn : Prostore::Connection) : Nil
    case @name
    when .starts_with?("sqlite")
      # Fresh per connection. Nothing to do.
    when "postgres"
      tables = [] of String
      conn.db.query_each("SELECT tablename FROM pg_tables WHERE schemaname = 'public'") do |rs|
        tables << rs.read(String)
      end
      tables.each { |table| conn.db.exec %(DROP TABLE IF EXISTS "#{table}" CASCADE) }
    end
  end

  # Execute raw SQL with `?` placeholders translated to the adapter's syntax.
  # The args array is explicitly typed `Array(DB::Any)` because crystal-pg's
  # encoder requires it (Tuple#to_a's inferred element type doesn't match).
  def exec(conn : Prostore::Connection, sql : String, *args) : Nil
    conn.db.exec(translate_qmarks(sql, conn.adapter), args: typed_args(args))
  end

  def query_one(conn : Prostore::Connection, sql : String, *args, as type : T.class) forall T
    conn.db.query_one(translate_qmarks(sql, conn.adapter), args: typed_args(args), as: type)
  end

  def query_one?(conn : Prostore::Connection, sql : String, *args, as type : T.class) forall T
    conn.db.query_one?(translate_qmarks(sql, conn.adapter), args: typed_args(args), as: type)
  end

  def query_each(conn : Prostore::Connection, sql : String, *args, & : DB::ResultSet ->)
    conn.db.query_each(translate_qmarks(sql, conn.adapter), args: typed_args(args)) do |rs|
      yield rs
    end
  end

  private def typed_args(args) : Array(::DB::Any)
    arr = [] of ::DB::Any
    args.each { |arg| arr << arg.as(::DB::Any) }
    arr
  end

  private def translate_qmarks(sql : String, adapter : Prostore::Adapter::Base) : String
    return sql if adapter.placeholder(1) == "?"
    i = 0
    sql.gsub("?") do
      i += 1
      adapter.placeholder(i)
    end
  end
end

BACKENDS = begin
  # `PROSTORE_TEST_PG_ONLY=1` (set by the test-postgres CI job) restricts
  # the matrix to Postgres so the shared specs run only against PG in
  # that job — SQLite is fully covered by the test-sqlite job. Default
  # mode picks up SQLite always and PG when its URL is set.
  if ENV["PROSTORE_TEST_PG_ONLY"]?
    pg_url = ENV["POSTGRES_URL"]? ||
             raise "PROSTORE_TEST_PG_ONLY requires POSTGRES_URL to be set"
    [TestBackend.new("postgres", pg_url)]
  else
    list = [TestBackend.new("sqlite", INTEGRATION_SQLITE_URL), TestBackend.new("sqlite file", INTEGRATION_SQLITE_FILE_URL)]
    if pg_url = ENV["POSTGRES_URL"]?
      list << TestBackend.new("postgres", pg_url)
    end
    list
  end
end
