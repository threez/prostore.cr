require "./spec_helper"
require "../../../src/prostore/tui/browser"

# SQLite details of search indexes (ADR-0018) and JSON indexes (ADR-0019).

enum FtsKind
  A
  B
end

enum FtsKindWide
  A
  B
  C
end

private class FtsDoc < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :kind, FtsKind
  field 4, :data, JSON::Any?
  search_index 1, [:title]
  json_index 2, :data, [:user, :email]
end

private class FtsDocWide < Prostore::Model
  table_name "fts_doc"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :kind, FtsKindWide
  field 4, :data, JSON::Any?
  search_index 1, [:title]
  json_index 2, :data, [:user, :email]
end

private class FtsUnindexed < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :data, JSON::Any?
  query :by_email, ->(email : String) { where(Prostore::Q.json_eq(:data, [:user, :email], email)) }
end

private class FtsNoSearch < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  query :find_text, ->(text : String) { search(text) }
end

private def fts_migrate(conn, model : Prostore::Model.class)
  Prostore::Migration::Runner.migrate(conn, [model] of Prostore::Model.class)
end

private def fts_add(title : String) : Int64?
  doc = FtsDoc.new
  doc.title = title
  doc.kind = FtsKind::A
  doc.save.id
end

describe "SQLite search and JSON indexes" do
  it "returns model row ids, not those of the search index" do
    with_sqlite_connection do |conn|
      fts_migrate(conn, FtsDoc)
      conn.exec("INSERT INTO fts_doc (id, title, kind) VALUES (100, 'first', 'A')")
      fts_add("second").should eq(101)
      FtsDoc.search("second").first!.id.should eq(101)
    end
  end

  it "keeps search working, and hand-made triggers, after a table rebuild" do
    with_sqlite_connection do |conn|
      fts_migrate(conn, FtsDoc)
      fts_add("first")
      conn.exec("CREATE TABLE audit (title TEXT)")
      conn.exec("CREATE TRIGGER audit_ai AFTER INSERT ON fts_doc BEGIN INSERT INTO audit VALUES (new.title); END")
      fts_migrate(conn, FtsDocWide)

      fts_add("second")
      FtsDoc.search("first").count.should eq(1)
      FtsDoc.search("second").count.should eq(1)
      conn.scalar("SELECT title FROM audit").should eq("second")
      conn.exec("INSERT INTO fts_doc_title_fts(fts_doc_title_fts, rank) VALUES ('integrity-check', 1)")
    end
  end

  it "recreates the search index if a trigger was lost" do
    with_sqlite_connection do |conn|
      fts_migrate(conn, FtsDoc)
      conn.exec("DROP TRIGGER fts_doc_title_fts_ai")
      fts_add("unseen")
      FtsDoc.search("unseen").count.should eq(0)
      fts_migrate(conn, FtsDoc)
      FtsDoc.search("unseen").count.should eq(1)
    end
  end

  it "does not replace an unrelated table with the index name" do
    with_sqlite_connection do |conn|
      conn.exec("CREATE TABLE fts_doc_title_fts (keep TEXT)")
      expect_raises(SQLite3::Exception, /already exists/) { fts_migrate(conn, FtsDoc) }
      conn.scalar("SELECT COUNT(*) FROM fts_doc_title_fts").should eq(0)
    end
  end

  it "hides the FTS5 tables from the TUI" do
    with_sqlite_connection do |conn|
      fts_migrate(conn, FtsDoc)
      Prostore::TUI::Browser.new(conn).tables.select(&.starts_with?("fts_")).should eq(["fts_doc"])
    end
  end

  it "uses the JSON index for json_eq" do
    with_sqlite_connection do |conn|
      fts_migrate(conn, FtsDoc)
      rendered = Prostore::Query::Renderer.render_select(
        "fts_doc", ["id"],
        Prostore::Query::Renderer::Plan.new(
          predicates: [Prostore::Q.json_eq(:data, [:user, :email], "x")] of Prostore::Query::AST::Predicate),
        conn.adapter)
      plan = [] of String
      conn.db.query_each("EXPLAIN QUERY PLAN " + rendered.sql, args: rendered.args) do |rs|
        3.times { rs.read }
        plan << rs.read(String)
      end
      plan.join.should contain("INDEX fts_doc_data_user_email_json_idx")
    end
  end

  it "requires indexes for named queries" do
    with_sqlite_connection do |conn|
      expect_raises(Prostore::SchemaError, /data->user->email/) { fts_migrate(conn, FtsUnindexed) }
      expect_raises(Prostore::SchemaError, /declares no search_index/) { fts_migrate(conn, FtsNoSearch) }
    end
  end

  it "upgrades bookkeeping written before index kinds existed" do
    with_sqlite_connection do |conn|
      fts_migrate(conn, FtsUnindexedPlain)
      %w[index_kind index_language index_path not_null_pending].each do |col|
        conn.exec("ALTER TABLE prostore_schema DROP COLUMN #{col}")
      end
      conn.exec("UPDATE prostore_meta SET value = '3' WHERE key = 'schema_version'")
      fts_migrate(conn, FtsUnindexedPlain)
      conn.scalar("SELECT value FROM prostore_meta WHERE key = 'schema_version'").should eq(Prostore::Migration::Internal::CURRENT_SCHEMA_VERSION.to_s)
      conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(1)
    end
  end
end

private class FtsUnindexedPlain < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  index 1, [:title]
end
