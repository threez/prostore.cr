require "prometheus"
require "../prostore"

# Exports the connection pool, the queries and the writer of SQLite as
# Prometheus metrics (ADR-0024).
#
# This file is optional and needs the shard
# [prometheus](https://github.com/threez/prometheus.cr). Add it to the
# `shard.yml` of your application and require this file explicitly:
#
# ```
# require "prostore"
# require "prostore/prometheus"
#
# registry = Prometheus::Registry.new
# registry.register Prostore::PrometheusCollector.new
# ```
#
# Every series has the label `database`, with the name given to the connection.
# To export several, add them all to the same collector, as a registry accepts
# each metric name once.
#
# - `prostore_pool_connections`: by `state`, `in_use`, `idle` or `connecting`
# - `prostore_pool_max_connections`: 0 means no limit
# - `prostore_query_duration_seconds`, `prostore_query_errors_total`: by
#   `operation`, and by `table` if `tables` is given
# - `prostore_sqlite_write_duration_seconds`: how long each write occupied the
#   only writer of SQLite, from its first statement to the end of the transaction
# - `prostore_sqlite_lock_wait_seconds`: how long `BEGIN IMMEDIATE` waited for it
# - `prostore_sqlite_busy_errors_total`: statements that failed because the
#   database was locked
#
# Everything that runs on the pool is measured, also migrations and SQL on
# `Connection#db`. A scrape runs no SQL.
class Prostore::PrometheusCollector
  include ::Prometheus::Collector

  # Upper bounds in seconds, from 0.1 ms to 10 s.
  BUCKETS = [0.0001, 0.0005, 0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1.0, 5.0, 10.0]

  # Names of all exported metrics.
  NAMES = [
    "prostore_pool_connections",
    "prostore_pool_max_connections",
    "prostore_query_duration_seconds",
    "prostore_query_errors_total",
    "prostore_sqlite_write_duration_seconds",
    "prostore_sqlite_lock_wait_seconds",
    "prostore_sqlite_busy_errors_total",
  ]

  @tables : Set(String)?
  @probes = [] of Probe
  # Scrapes can run on another thread
  @lock = Mutex.new

  # Exports one connection, by default `Prostore.default_connection`.
  def self.new(connection : Connection = Prostore.default_connection, name : String = "default", *,
               tables = nil, buckets : Array(Float64) = BUCKETS)
    new({name => connection}, tables: tables, buckets: buckets)
  end

  # Exports several connections by name.
  #
  # `tables` adds the label `table` to the metrics of queries. It is a list of
  # models or names of tables, or `:all` for all models. Each one can add about
  # 90 series to every database. Other queries have an empty label.
  def initialize(connections : Hash(String, Connection), *, tables = nil, buckets : Array(Float64) = BUCKETS)
    @tables = names = PrometheusCollector.table_names(tables)
    labels = names ? ["database", "operation", "table"] : ["database", "operation"]
    @durations = ::Prometheus::Histogram.new("prostore_query_duration_seconds",
      "Time in the database for a statement and its rows.", labels, buckets)
    @errors = ::Prometheus::Counter.new("prostore_query_errors_total", "Statements that failed.", labels)
    @writes = ::Prometheus::Histogram.new("prostore_sqlite_write_duration_seconds",
      "Time a write occupied the writer of SQLite.", ["database"], buckets)
    @waits = ::Prometheus::Histogram.new("prostore_sqlite_lock_wait_seconds",
      "Time BEGIN IMMEDIATE waited for the write lock of SQLite.", ["database"], buckets)
    @busy = ::Prometheus::Counter.new("prostore_sqlite_busy_errors_total",
      "Statements that failed because the SQLite database was locked.", ["database"])
    connections.each { |name, connection| add(connection, name) }
  end

  # Exports another connection. Raises `ArgumentError` if the connection or the
  # name is already in use.
  def add(connection : Connection, name : String) : Nil
    @lock.synchronize do
      if @probes.any? { |probe| probe.name == name || probe.database.same?(connection.db) }
        raise ArgumentError.new("Database #{name.inspect} is already exported")
      end
      writer = if connection.adapter.is_a?(Adapter::SQLite::Adapter) && !connection.adapter.is_a?(Adapter::SQLite::ServiceAdapter)
                 Writer.new(@writes.labels(name), @waits.labels(name), @busy.labels(name))
               end
      probe = Probe.new(name, connection.db, @durations, @errors, @tables, writer)
      @probes << probe
      Probe.start(probe)
    end
  end

  # Stops exporting `connection` and forgets its values. Call it before closing
  # a connection that the application replaces.
  def remove(connection : Connection) : Nil
    @lock.synchronize do
      probe = @probes.find(&.database.same?(connection.db)) || return
      @probes.delete(probe)
      Probe.stop(probe)
      probe.forget
      {@writes, @waits, @busy}.each(&.remove(probe.name))
    end
  end

  def family_names : Array(String)
    NAMES.dup
  end

  def collect : Array(::Prometheus::MetricFamily)
    probes = @lock.synchronize { @probes.dup }
    pool = ::Prometheus::MetricFamily.new("prostore_pool_connections", "Connections of the pool.", :gauge)
    max = ::Prometheus::MetricFamily.new("prostore_pool_max_connections", "Largest size of the pool, 0 means no limit.", :gauge)
    probes.each do |probe|
      stats = probe.database.pool.stats
      in_use = {stats.open_connections - stats.idle_connections, 0}.max
      {"in_use" => in_use, "idle" => stats.idle_connections, "connecting" => stats.in_flight_connections}.each do |state, count|
        pool.add(pool.name, count.to_f64, [{"database", probe.name}, {"state", state}])
      end
      max.add(max.name, stats.max_connections.to_f64, [{"database", probe.name}])
    end
    [pool, max] + @durations.collect + @errors.collect + @writes.collect + @waits.collect + @busy.collect
  end

  # :nodoc:
  def self.table_names(tables) : Set(String)?
    case tables
    when Nil then nil
    when Symbol
      raise ArgumentError.new("tables has to be :all or a list, not #{tables.inspect}") unless tables == :all
      Prostore.models.map(&.prostore_table_name).to_set
    when Enumerable
      names = Set(String).new
      tables.each { |table| names << (table.is_a?(String) ? table : table.prostore_table_name) }
      names
    end
  end

  # :nodoc:
  enum Operation
    Select
    Insert
    Update
    Delete
    Transaction
    Other
  end

  # :nodoc:
  # What the text of a statement tells. Kept with the statement, which the
  # drivers use again for the same text.
  class Description
    FIRST_WORD = /\A(?:\s+|--[^\n]*\n|\/\*.*?\*\/|\()*([a-z]+)(?:\s+(IMMEDIATE|EXCLUSIVE)\b)?/im
    TABLE      = /\b(?:FROM|INTO|UPDATE)\s+(?:(?:"[^"]+"|\w+)\.)?(?:"((?:[^"]|"")+)"|(\w+))/i

    getter operation : Operation
    # Whether it asks for the write lock of SQLite, and does nothing else.
    getter? locks : Bool
    getter? pragma : Bool

    # The main table, the first one that is named.
    getter table : String { main_table }

    def initialize(@sql : String)
      match = FIRST_WORD.match(@sql) if @sql.valid_encoding?
      word = match.try(&.[1].upcase)
      @operation = case word
                   when "SELECT"                                                              then Operation::Select
                   when "INSERT", "REPLACE"                                                   then Operation::Insert
                   when "UPDATE"                                                              then Operation::Update
                   when "DELETE"                                                              then Operation::Delete
                   when "BEGIN", "START", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE" then Operation::Transaction
                   else                                                                            Operation::Other
                   end
      @locks = word == "BEGIN" && !match.try(&.[2]?).nil?
      @pragma = word == "PRAGMA"
    end

    private def main_table : String
      match = TABLE.match(@sql) if @sql.valid_encoding?
      return "" if match.nil?
      match[1]?.try(&.gsub(%(""), %("))) || match[2]
    end
  end

  # :nodoc:
  # The metrics of the writer of one SQLite database.
  record Writer, durations : ::Prometheus::HistogramChild, waits : ::Prometheus::HistogramChild, busy : ::Prometheus::CounterChild

  # :nodoc:
  # Receives what happens on one database, for one collector.
  class Probe
    private record Series, duration : ::Prometheus::HistogramChild, errors : ::Prometheus::CounterChild

    # Replaced as a whole, so that statements can read it without a lock.
    @@active = [] of Probe
    @@lock = Mutex.new

    def self.start(probe : Probe) : Nil
      @@lock.synchronize { @@active += [probe] }
    end

    def self.stop(probe : Probe) : Nil
      @@lock.synchronize { @@active -= [probe] }
    end

    def self.active?(context : DB::ConnectionContext) : Bool
      @@active.any?(&.database.same?(context))
    end

    def self.each(context : DB::ConnectionContext, & : Probe ->) : Nil
      @@active.each { |probe| yield probe if probe.database.same?(context) }
    end

    @others : Array(Series?)
    @tables : Hash(String, Array(Series?))?

    getter name : String
    getter database : DB::Database
    getter writer : Writer?

    def initialize(@name, @database, @durations : ::Prometheus::Histogram, @errors : ::Prometheus::Counter,
                   tables : Set(String)?, @writer)
      # Created when they are first used, so that a scrape has no empty ones.
      @others = Array(Series?).new(Operation.values.size, nil)
      @tables = tables.try &.to_h { |table| {table, Array(Series?).new(Operation.values.size, nil)} }
    end

    def query(description : Description, elapsed : Time::Span, failed : Bool) : Nil
      table = ""
      list = @others
      if (tables = @tables) && (found = tables[description.table]?)
        table, list = description.table, found
      end
      operation = description.operation
      series = list[operation.value] ||= create(operation, table)
      series.duration.observe(elapsed.total_seconds)
      series.errors.inc if failed
    end

    private def create(operation : Operation, table : String) : Series
      values = labels(operation, table)
      Series.new(@durations.labels(values), @errors.labels(values))
    end

    private def labels(operation : Operation, table : String) : Array(String)
      values = [@name, operation.to_s.downcase]
      values << table if @tables
      values
    end

    # Remove the series from the metrics.
    def forget : Nil
      ([""] + (@tables.try(&.keys) || [] of String)).each do |table|
        Operation.each do |operation|
          values = labels(operation, table)
          {@durations, @errors}.each do |metric|
            values.size == 3 ? metric.remove(values[0], values[1], values[2]) : metric.remove(values[0], values[1])
          end
        end
      end
    end
  end
end

# ---- measuring in crystal-db and its drivers ----
#
# prostore calls crystal-db in many places, and so do applications with
# `Connection#db`. Only the statements see all of it. Databases that no
# collector exports cost one comparison.

lib LibSQLite3
  fun prostore_txn_state = sqlite3_txn_state(db : SQLite3, schema : UInt8*) : Int32
  fun prostore_stmt_readonly = sqlite3_stmt_readonly(stmt : Statement) : Int32
end

# :nodoc:
abstract class DB::Statement
  @prostore_description : Prostore::PrometheusCollector::Description?

  def_around_query_or_exec do |_args|
    if Prostore::PrometheusCollector::Probe.active?(connection.context)
      started = Time.instant
      begin
        result = yield
      rescue ex
        prostore_finish(started, Time.instant - started, ex)
        raise ex
      end
      if result.is_a?(DB::ResultSet)
        # Not finished before the rows are read.
        result.prostore_measure(started)
      else
        prostore_finish(started, Time.instant - started, nil)
      end
      result
    else
      yield
    end
  end

  # :nodoc:
  # Called while the statement still has its connection.
  def prostore_finish(started : Time::Instant, elapsed : Time::Span, error : ::Exception?) : Nil
    description = @prostore_description ||= Prostore::PrometheusCollector::Description.new(command)
    Prostore::PrometheusCollector::Probe.each(connection.context, &.query(description, elapsed, !error.nil?))
    prostore_finish_write(description, started, elapsed, error)
  end

  protected def prostore_finish_write(description, started, elapsed, error) : Nil
  end
end

# :nodoc:
abstract class DB::ResultSet
  # Time in the database so far, nil if it is not measured.
  @prostore_elapsed : Time::Span?
  @prostore_started : Time::Instant?
  @prostore_closing : Time::Instant?
  @prostore_error : ::Exception?

  # :nodoc:
  def prostore_measure(started : Time::Instant) : Nil
    @prostore_started = started
    @prostore_elapsed = Time.instant - started
  end

  def close
    @prostore_closing = Time.instant if @prostore_elapsed
    super
  end

  # The drivers call this after they have ended the statement. It gives the
  # connection back, which may close it.
  protected def do_close
    if (elapsed = @prostore_elapsed) && (started = @prostore_started) && (closing = @prostore_closing)
      @prostore_elapsed = nil
      statement.prostore_finish(started, elapsed + (Time.instant - closing), @prostore_error)
    end
    previous_def
  end
end

# SQLite computes each row when it is asked for, so most of the time and of the
# errors of a query are in `move_next`.
macro finished
  {% for type in DB::ResultSet.all_subclasses %}
    {% if type.methods.any? { |method| method.name == "move_next" } %}
      # :nodoc:
      class ::{{ type }}
        def move_next : Bool
          elapsed = @prostore_elapsed
          return previous_def if elapsed.nil?
          started = Time.instant
          begin
            previous_def
          rescue ex
            @prostore_error = ex
            raise ex
          ensure
            @prostore_elapsed = elapsed + (Time.instant - started)
          end
        end
      end
    {% end %}
  {% end %}
end

# :nodoc:
class SQLite3::Connection
  # Since when it holds the write lock.
  # :nodoc:
  property prostore_writing_since : Time::Instant?
end

# :nodoc:
class SQLite3::Statement
  SQLITE_BUSY      = 5
  SQLITE_LOCKED    = 6
  SQLITE_TXN_WRITE = 2

  protected def prostore_finish_write(description, started, elapsed, error) : Nil
    connection = sqlite3_connection
    busy = error.is_a?(SQLite3::Exception) && (error.code & 0xff).in?(SQLITE_BUSY, SQLITE_LOCKED)
    since = connection.prostore_writing_since
    written = nil

    if LibSQLite3.prostore_txn_state(connection, nil) == SQLITE_TXN_WRITE
      # The time before the lock was granted is the time it waited.
      connection.prostore_writing_since ||= description.locks? ? Time.instant : started
    elsif since
      connection.prostore_writing_since = nil
      written = Time.instant - since
    elsif !busy && !description.operation.transaction? && !description.pragma? && LibSQLite3.prostore_stmt_readonly(self) == 0
      # A transaction of its own
      written = elapsed
    end

    Prostore::PrometheusCollector::Probe.each(connection.context) do |probe|
      next unless writer = probe.writer
      writer.durations.observe(written.total_seconds) if written
      writer.waits.observe(elapsed.total_seconds) if description.locks?
      writer.busy.inc if busy
    end
  end
end
