require "../spec_helper"

# PostgreSQL SQL for search and JSON indexes, without a server.

private PG_DDL = Prostore::Adapter::Postgres::DDL

private def search_idx
  Prostore::Schema::Index.new(1, "doc_fts", ["title", "body"], false, nil, kind: "search", language: "english")
end

private def json_idx
  Prostore::Schema::Index.new(2, "doc_json", ["data"], false, nil, kind: "json", path: ["user", "it's"])
end

describe "PostgreSQL search and JSON index SQL" do
  it "renders the search index" do
    PG_DDL.render_create_index("doc", search_idx, concurrently: true).should eq(
      %(CREATE INDEX CONCURRENTLY IF NOT EXISTS "doc_fts" ON "doc" USING GIN ) +
      %((to_tsvector('english'::regconfig, coalesce("title", '') || ' ' || coalesce("body", '')))))
  end

  it "renders the JSON index" do
    PG_DDL.render_create_index("doc", json_idx).should eq(
      %(CREATE INDEX IF NOT EXISTS "doc_json" ON "doc" (("data" #> '{"user","it''s"}'))))
  end
end

describe "index steps" do
  it "round-trip through the persisted plan" do
    [search_idx, json_idx].each do |idx|
      encoded = Prostore::Steps::Codec.encode(Prostore::Steps::Kind::AddIndex.new("doc", idx))
      decoded = Prostore::Steps::Codec.decode(encoded[:kind], encoded[:params])
      decoded.as(Prostore::Steps::Kind::AddIndex).index.should eq(idx)
    end
  end
end

describe Prostore::Query::SearchQuery do
  it "parses words, phrases and prefixes" do
    Prostore::Query::SearchQuery.parse(%(one "two three" fo* "a b"* - "")).map { |term| {term.text, term.prefix} }
      .should eq([{"one", false}, {"two three", false}, {"fo", true}, {"a b", true}])
  end
end
