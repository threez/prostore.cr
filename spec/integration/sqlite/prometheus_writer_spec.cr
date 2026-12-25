require "../shared/spec_helper"
require "../../../src/prostore/prometheus"

# What the Prometheus collector shows of the only writer of SQLite (ADR-0024).

private class PwItem < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

private INSERT = "INSERT INTO pw_item (name) VALUES ('raw')"

private class Metrics
  def initialize(@collector : Prostore::PrometheusCollector)
  end

  private def value(name : String, suffix = "") : Float64
    @collector.collect.find!(&.name.== name).samples.find!(&.name.== name + suffix).value
  end

  # {writes, waits, busy errors}
  def counts : {Int32, Int32, Int32}
    {value("prostore_sqlite_write_duration_seconds", "_count").to_i, value("prostore_sqlite_lock_wait_seconds", "_count").to_i,
     value("prostore_sqlite_busy_errors_total").to_i}
  end

  def during(&) : {Int32, Int32, Int32}
    before = counts
    yield
    after = counts
    {after[0] - before[0], after[1] - before[1], after[2] - before[2]}
  end

  def writing : Float64
    value("prostore_sqlite_write_duration_seconds", "_sum")
  end

  def waiting : Float64
    value("prostore_sqlite_lock_wait_seconds", "_sum")
  end
end

private def with_metrics(timeout : Int32 = 0, &)
  backend = TestBackend.new("sqlite file", INTEGRATION_SQLITE_FILE_URL.sub("busy_timeout=5000", "busy_timeout=#{timeout}"))
  backend.with_connection do |conn|
    Prostore.migrate(conn, [PwItem] of Prostore::Model.class)
    other = Prostore::Connection.open(backend.current_url)
    collector = Prostore::PrometheusCollector.new(conn)
    begin
      yield Metrics.new(collector), conn, other
    ensure
      collector.remove(conn)
      other.close
    end
  end
end

private def item(name = "one") : PwItem
  record = PwItem.new
  record.name = name
  record
end

describe "SQLite: Prometheus metrics of the writer" do
  it "counts each write once" do
    with_metrics do |metrics, conn, _|
      metrics.during { item.save }.should eq({1, 0, 0})
      metrics.during { conn.transaction { 3.times { item.save } } }.should eq({1, 0, 0})
      metrics.during { conn.transaction { conn.transaction { item.save }; item.save } }.should eq({1, 0, 0})
      metrics.during { conn.transaction { item.save; raise DB::Rollback.new } }.should eq({1, 0, 0})
      metrics.during { PwItem.insert_all([item, item]) }.should eq({1, 0, 0})
      metrics.during { conn.query_each("#{INSERT} RETURNING id") { } }.should eq({1, 0, 0})
      metrics.during { conn.query_one("#{INSERT} RETURNING id", &.read(Int64)) }.should eq({1, 0, 0})
      metrics.during { conn.exec("CREATE TABLE pw_other (id INTEGER)") }.should eq({1, 0, 0})
    end
  end

  it "does not count reading" do
    with_metrics do |metrics, conn, _|
      metrics.during { PwItem.all.to_a }.should eq({0, 0, 0})
      metrics.during { conn.transaction { PwItem.all.to_a } }.should eq({0, 0, 0})
      metrics.during { conn.transaction { } }.should eq({0, 0, 0})
      metrics.during { conn.exec("PRAGMA foreign_keys = ON") }.should eq({0, 0, 0})
    end
  end

  it "measures from the first write to the end of the transaction" do
    with_metrics do |metrics, conn, _|
      conn.transaction do
        PwItem.all.count
        sleep 60.milliseconds
        item.save
      end
      metrics.writing.should be < 0.05
      conn.transaction do
        item.save
        sleep 60.milliseconds
      end
      metrics.writing.should be >= 0.06
    end
  end

  it "counts what fails because the database is locked" do
    with_metrics do |metrics, conn, other|
      other.transaction(immediate: true) do
        metrics.during { expect_raises(Exception, /locked/) { conn.exec(INSERT) } }.should eq({0, 0, 1})
        metrics.during { expect_raises(Exception, /locked/) { conn.query_each("#{INSERT} RETURNING id") { } } }.should eq({0, 0, 1})
        metrics.during { expect_raises(Exception, /locked/) { conn.transaction(immediate: true) { } } }.should eq({0, 1, 1})
      end
      metrics.during { conn.exec(INSERT) }.should eq({1, 0, 0})
    end
  end

  it "counts a commit that fails, and the write until it succeeds" do
    with_metrics do |metrics, conn, other|
      # In the default journal mode, a reader holds up the commit.
      other.with_connection do |reader|
        result = reader.query("SELECT * FROM prostore_meta")
        result.move_next.should be_true
        conn.with_connection do |db_conn|
          metrics.during { db_conn.exec("BEGIN"); db_conn.exec(INSERT) }.should eq({0, 0, 0})
          metrics.during { expect_raises(Exception, /locked/) { db_conn.exec("COMMIT") } }.should eq({0, 0, 1})
          result.close
          metrics.during { db_conn.exec("COMMIT") }.should eq({1, 0, 0})
        end
      end
      PwItem.all.count.should eq(1)
    end
  end

  it "measures the wait for the lock apart from the write" do
    with_metrics(timeout: 100) do |metrics, conn, other|
      metrics.during { conn.transaction(immediate: true) { item.save } }.should eq({1, 1, 0})
      metrics.waiting.should be < 0.05
      other.transaction(immediate: true) do
        expect_raises(Exception, /locked/) { conn.transaction(immediate: true) { } }
      end
      metrics.waiting.should be >= 0.09
      metrics.writing.should be < 0.05
    end
  end
end
