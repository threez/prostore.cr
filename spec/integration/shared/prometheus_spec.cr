require "./spec_helper"
require "../../../src/prostore/prometheus"

# The Prometheus collector (ADR-0024). The writer of SQLite has its own specs in
# `integration/sqlite`.

private class PmAuthor < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

private class PmBook < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :author_id, Int64?
  foreign_key 1, [:author_id], references: PmAuthor
  search_index 1, [:title], language: :english
end

PM_QUERIES = "prostore_query_duration_seconds"
PM_ERRORS  = "prostore_query_errors_total"

private def with_metrics(backend, tables = nil, &)
  backend.with_connection do |conn|
    Prostore.migrate(conn, [PmAuthor, PmBook] of Prostore::Model.class)
    collector = Prostore::PrometheusCollector.new(conn, tables: tables)
    begin
      yield collector, conn
    ensure
      collector.remove(conn)
    end
  end
end

private def samples(collector, family : String, suffix = "") : Hash(String, Float64)
  collector.collect.find!(&.name.== family).samples.select(&.name.== "#{family}#{suffix}")
    .to_h { |sample| {sample.labels.reject { |name, _| name == "database" }.map(&.[1]).join(" ").strip, sample.value} }
end

# How many statements the block ran, by operation and table.
private def counted(collector, family = PM_QUERIES, &) : Hash(String, Int32)
  suffix = family == PM_QUERIES ? "_count" : ""
  before = samples(collector, family, suffix)
  yield
  samples(collector, family, suffix).transform_values(&.to_i).map { |key, value| {key, value - before.fetch(key, 0.0).to_i} }
    .reject(&.[1].zero?).to_h
end

private def seconds(collector, operation : String) : Float64
  samples(collector, PM_QUERIES, "_sum")[operation]? || 0.0
end

private def book(title = "One", author : Int64? = nil) : PmBook
  record = PmBook.new
  record.title = title
  record.author_id = author
  record
end

BACKENDS.each do |backend|
  describe "#{backend.name}: Prometheus collector" do
    it "counts every statement once" do
      with_metrics(backend) do |collector, conn|
        record = book
        counted(collector) { record.save }.should eq({"insert" => 1})
        record.title = "Two"
        counted(collector) { record.save }.should eq({"update" => 1})
        counted(collector) { PmBook.all.to_a }.should eq({"select" => 1})
        counted(collector) { PmBook.all.count }.should eq({"select" => 1})
        counted(collector) { PmBook.all.first }.should eq({"select" => 1})
        counted(collector) { record.destroy }.should eq({"delete" => 1})
        counted(collector) { conn.db.scalar("SELECT 1") }.should eq({"select" => 1})
        counted(collector) { conn.db.query_all("SELECT 1", as: Int32) }.should eq({"select" => 1})
        counted(collector) { conn.exec("CREATE TABLE pm_other (id INTEGER)") }.should eq({"other" => 1})
        counted(collector) { PmBook.insert_all([book, book]) }.should eq({"transaction" => 2, "insert" => 1})
        counted(collector) { conn.exec("  -- why\n/* not */ DELETE FROM pm_other") }.should eq({"delete" => 1})
      end
    end

    it "counts transactions and savepoints" do
      with_metrics(backend) do |collector, conn|
        counted(collector) { conn.transaction { book.save } }.should eq({"transaction" => 2, "insert" => 1})
        counted(collector) { conn.transaction { raise DB::Rollback.new } }.should eq({"transaction" => 2})
        counted(collector) { conn.transaction { conn.transaction { book.save } } }.should eq({"transaction" => 4, "insert" => 1})
      end
    end

    it "counts errors, and raises them unchanged" do
      with_metrics(backend) do |collector, conn|
        record = book
        record.save
        errors = counted(collector, PM_ERRORS) do
          expect_raises(SQLite3::Exception | PQ::PQError, /unique/i) do
            backend.exec(conn, "INSERT INTO pm_book (id, title) VALUES (?, 'again')", record.id)
          end
        end
        errors.should eq({"insert" => 1})
        PmBook.all.count.should eq(1)
      end
    end

    it "counts errors that appear while the rows are read" do
      with_metrics(backend) do |collector, conn|
        record = book
        record.save
        sql = "INSERT INTO pm_book (id, title) VALUES (#{record.id}, 'again') RETURNING id"
        errors = counted(collector, PM_ERRORS) do
          expect_raises(SQLite3::Exception | PQ::PQError, /unique/i) { conn.query_each(sql) { } }
        end
        errors.should eq({"insert" => 1})
        counted(collector) { expect_raises(Exception) { conn.query_each(sql) { } } }.should eq({"insert" => 1})
      end
    end

    it "measures the database, not what the application does with the rows" do
      with_metrics(backend) do |collector, _|
        3.times { book.save }
        before = seconds(collector, "select")
        counted(collector) { PmBook.all.each { sleep 40.milliseconds } }.should eq({"select" => 1})
        (seconds(collector, "select") - before).should be < 0.1
      end
    end

    it "counts a result once that is not read to the end, or closed twice" do
      with_metrics(backend) do |collector, conn|
        3.times { book.save }
        used = counted(collector) do
          conn.with_connection do |db_conn|
            result = db_conn.query("SELECT id FROM pm_book")
            result.move_next.should be_true
            result.close
            result.close
          end
        end
        used.should eq({"select" => 1})
        PmBook.all.count.should eq(3)
      end
    end

    it "shows the pool" do
      with_metrics(backend) do |collector, conn|
        conn.exec("SELECT 1")
        states = -> { samples(collector, "prostore_pool_connections") }
        states.call["in_use"].should eq(0)
        idle = states.call["idle"]
        idle.should be >= 1
        conn.with_connection do
          states.call["in_use"].should eq(1)
          states.call["idle"].should eq(idle - 1)
        end
        states.call.should eq({"in_use" => 0, "idle" => idle, "connecting" => 0})
        expected = URI.parse(backend.current_url).query_params["max_pool_size"]?.try(&.to_f) || 0.0
        samples(collector, "prostore_pool_max_connections").should eq({"" => expected})
      end
    end

    it "adds the chosen tables, and leaves the others empty" do
      with_metrics(backend, tables: [PmBook]) do |collector, conn|
        author = PmAuthor.new
        author.name = "Ada"
        counted(collector) { author.save }.should eq({"insert" => 1})
        record = book(author: author.id)
        counted(collector) { record.save }.should eq({"insert pm_book" => 1})
        record.title = "Two"
        counted(collector) { record.save }.should eq({"update pm_book" => 1})
        counted(collector) { PmBook.all.limit(1).count }.should eq({"select pm_book" => 1})
        counted(collector) { PmBook.all.joins(PmAuthor).to_a }.should eq({"select pm_book" => 1})
        counted(collector) { PmAuthor.all.joins(PmBook).to_a }.should eq({"select" => 1})
        counted(collector) { PmBook.search("two").to_a.size.should eq(1) }.should eq({"select pm_book" => 1})
        counted(collector) { PmBook.insert_all([book, book]) }.should eq({"transaction" => 2, "insert pm_book" => 1})
        counted(collector) { conn.exec("DELETE FROM pm_book") }.should eq({"delete pm_book" => 1})
        counted(collector) { conn.scalar("SELECT 'from nowhere'") }.should eq({"select" => 1})
        counted(collector) { conn.scalar("SELECT COUNT(*) FROM prostore_meta") }.should eq({"select" => 1})
      end
    end

    it "takes names, with any characters" do
      with_metrics(backend, tables: ["pm book", PmAuthor]) do |collector, conn|
        conn.exec(%(CREATE TABLE "pm book" (id INTEGER)))
        counted(collector) { conn.exec(%(INSERT INTO "pm book" (id) VALUES (1))) }.should eq({"insert pm book" => 1})
        schema = conn.adapter.is_a?(Prostore::Adapter::Postgres::Adapter) ? "public" : "main"
        counted(collector) { conn.scalar(%(SELECT id FROM #{schema}."pm book")) }.should eq({"select pm book" => 1})
        counted(collector) { PmAuthor.all.to_a }.should eq({"select pm_author" => 1})
      end
    end

    it "keeps databases apart, and stops with `remove`" do
      with_metrics(backend) do |collector, conn|
        other = Prostore::Connection.open("sqlite3::memory:")
        begin
          counted(collector) { other.exec("SELECT 1") }.should be_empty
          expect_raises(ArgumentError, "default") { collector.add(other, "default") }
          expect_raises(ArgumentError, "again") { collector.add(conn, "again") }
          collector.add(other, "other")
          other.exec("SELECT 1")
          conn.exec("SELECT 1")
          databases = -> { collector.collect.flat_map(&.samples).compact_map(&.labels.to_h["database"]?).uniq!.sort! }
          databases.call.should eq(["default", "other"])
          collector.remove(other)
          other.exec("SELECT 1")
          databases.call.should eq(["default"])
        ensure
          other.close
        end
      end
    end
  end
end

describe Prostore::PrometheusCollector do
  it "can be registered and written in both formats" do
    TestBackend.new("sqlite", INTEGRATION_SQLITE_URL).with_connection do |conn|
      [nil, ["some"]].each do |tables|
        collector = Prostore::PrometheusCollector.new(tables: tables)
        registry = Prometheus::Registry.new
        registry.register(collector)
        conn.exec("SELECT 1")
        families = collector.collect
        families.map(&.name).should eq(collector.family_names)
        families.flat_map(&.samples).any?(&.labels.any?(&.[0].== "table")).should eq(!tables.nil?)

        text = Prometheus::Encoder::Text.encode(registry.gather)
        Prometheus::Parser.new(openmetrics: false).parse(text).size.should eq(families.size)
        text = Prometheus::Encoder::OpenMetrics.encode(registry.gather)
        Prometheus::Parser.new(openmetrics: true).parse(text).size.should eq(families.size)
        collector.remove(conn)
        collector.collect.flat_map(&.samples).should be_empty
      end
    end
  end

  it "takes all models with `:all`" do
    names = Prostore::PrometheusCollector.table_names(:all) || fail "no names"
    names.should contain("pm_book")
    names.size.should eq(Prostore.models.map(&.prostore_table_name).uniq!.size)
    expect_raises(ArgumentError, ":some") { Prostore::PrometheusCollector.table_names(:some) }
  end
end
