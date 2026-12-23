require "./spec_helper"

# Full-text search (ADR-0018).

private class SearchPlain < Prostore::Model
  table_name "search_doc"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :body, String?
end

private class SearchDoc < Prostore::Model
  table_name "search_doc"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :body, String?
  search_index 1, [:title, :body], language: :english

  query :matching, ->(text : String) { search(text) }
end

private class SearchRenamed < Prostore::Model
  table_name "search_doc"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :body, String?
  search_index 1, [:title, :body], language: :english, name: "docs_search"
end

private class SearchReserved < Prostore::Model
  table_name "search_doc"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :body, String?
  reserved_index 1
end

private class SearchChanged < Prostore::Model
  table_name "search_doc"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :body, String?
  search_index 1, [:title, :body], language: :simple
end

private class SearchTwo < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :body, String
  search_index 1, [:title]
  search_index 2, [:body]
end

private class SearchFieldsRenamed < Prostore::Model
  table_name "search_doc"
  field 1, :number, Int64, primary: true, auto_increment: true
  field 2, :body, String
  field 3, :title, String?
  search_index 1, [:body, :title], language: :english, name: "docs_search"
end

private class SearchOtherField < Prostore::Model
  table_name "search_doc"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :body, String?
  search_index 1, [:title], language: :english, name: "docs_search"
end

private def search_migrate(conn, model : Prostore::Model.class)
  Prostore::Migration::Runner.migrate(conn, [model] of Prostore::Model.class)
end

private def add_doc(title : String, body : String? = nil) : SearchDoc
  doc = SearchDoc.new
  doc.title = title
  doc.body = body
  doc.save
end

private def titles(query) : Array(String)
  query.to_a.map(&.title)
end

BACKENDS.each do |backend|
  describe "#{backend.name}: search_index" do
    it "finds words, phrases and prefixes" do
      backend.with_connection do |conn|
        search_migrate(conn, SearchDoc)
        add_doc("Crystal guide", "Compiling fast programs")
        add_doc("Fast food", nil)
        add_doc("Other", "nothing here")

        titles(SearchDoc.search("fast").order_by(:id)).should eq(["Crystal guide", "Fast food"])
        titles(SearchDoc.search("FAST crystal")).should eq(["Crystal guide"])
        titles(SearchDoc.search(%("fast programs"))).should eq(["Crystal guide"])
        titles(SearchDoc.search(%("programs fast"))).should be_empty
        titles(SearchDoc.search("crys*")).should eq(["Crystal guide"])
        titles(SearchDoc.search("crys")).should be_empty
        titles(SearchDoc.search("compiled")).should eq(["Crystal guide"]) # stemming
        titles(SearchDoc.matching("food")).should eq(["Fast food"])
      end
    end

    it "treats query syntax in user input as text" do
      backend.with_connection do |conn|
        search_migrate(conn, SearchDoc)
        add_doc("foo bar")
        ["foo) OR (x", "title:foo", "foo & !", "'", "\"", "\"foo", "foo:*", "NOT", "^foo", "-", "", "*", "f'o\\o*", "\0foo"].each do |text|
          SearchDoc.search(text).to_a.size.should be <= 1
        end
        SearchDoc.search("").count.should eq(0)
        SearchDoc.search("- & \"").count.should eq(0)
        SearchDoc.search("foo & bar").count.should eq(1)
      end
    end

    it "follows updates and deletes" do
      backend.with_connection do |conn|
        search_migrate(conn, SearchDoc)
        doc = add_doc("apple", "shared")
        doc.title = "banana"
        doc.save
        SearchDoc.search("apple").count.should eq(0)
        SearchDoc.search("banana shared").count.should eq(1)
        doc.destroy
        SearchDoc.search("banana").count.should eq(0)
      end
    end

    it "orders by relevance and combines with other clauses" do
      backend.with_connection do |conn|
        search_migrate(conn, SearchDoc)
        add_doc("one", "word and a lot of other unrelated text that makes this row long")
        add_doc("two", "word word word")
        add_doc("three", "unrelated")

        titles(SearchDoc.search("word")).should eq(["two", "one"])
        titles(SearchDoc.search("word").order_by(:id)).should eq(["one", "two"])
        titles(SearchDoc.search("word").limit(1)).should eq(["two"])
        titles(SearchDoc.where(title: "one").search("word")).should eq(["one"])
        titles(SearchDoc.search("word").select(:title).where(Prostore::Q.ne(:title, "two"))).should eq(["one"])
        SearchDoc.search("word").count.should eq(2)
        SearchDoc.search("word").exists?.should be_true
      end
    end

    # With a fixed name: renaming the index would build it again anyway.
    it "follows renamed fields and a renamed key" do
      backend.with_connection do |conn|
        search_migrate(conn, SearchRenamed)
        kept = add_doc("apple", "red")
        changed = add_doc("pear", "green")
        expect_raises(Prostore::SchemaError, /column set changed/) { search_migrate(conn, SearchOtherField) }

        # Swaps both fields.
        2.times { search_migrate(conn, SearchFieldsRenamed) }
        conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(2)
        conn.adapter.introspect_table("search_doc").indexes.size.should eq(1)
        SearchFieldsRenamed.search("apple red").first!.number.should eq(kept.id)

        row = SearchFieldsRenamed.search("green").first!
        {row.number, row.body, row.title}.should eq({changed.id, "pear", "green"})
        row.title = "yellow"
        row.save
        SearchFieldsRenamed.search("green").count.should eq(0)
        SearchFieldsRenamed.search("yellow pear").count.should eq(1)
        row.destroy
        SearchFieldsRenamed.search("pear").count.should eq(0)
        if backend.name.starts_with?("sqlite")
          # Compares the index with the rows of the table.
          conn.exec("INSERT INTO docs_search(docs_search, rank) VALUES ('integrity-check', 1)")
        end
      end
    end

    it "indexes existing rows, survives a rename and can be reserved" do
      backend.with_connection do |conn|
        search_migrate(conn, SearchPlain)
        row = SearchPlain.new
        row.title = "existing"
        row.save

        search_migrate(conn, SearchDoc)
        SearchDoc.search("existing").count.should eq(1)

        search_migrate(conn, SearchRenamed)
        SearchRenamed.search("existing").count.should eq(1)
        conn.adapter.introspect_table("search_doc").indexes.map(&.name).should eq(["docs_search"])

        search_migrate(conn, SearchReserved)
        conn.adapter.introspect_table("search_doc").indexes.should be_empty
        row.title = "still writable"
        row.save
      end
    end

    it "rejects a changed language and does nothing when unchanged" do
      backend.with_connection do |conn|
        search_migrate(conn, SearchDoc)
        search_migrate(conn, SearchDoc)
        conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(1)
        expect_raises(Prostore::SchemaError, /kind, language or path changed/) do
          search_migrate(conn, SearchChanged)
        end
      end
    end

    it "needs a tag when there are several search indexes" do
      backend.with_connection do |conn|
        search_migrate(conn, SearchTwo)
        row = SearchTwo.new
        row.title = "alpha"
        row.body = "beta"
        row.save
        expect_raises(Prostore::Error, /several search indexes/) { SearchTwo.search("beta") }
        SearchTwo.search("beta", index: 1).count.should eq(0)
        SearchTwo.search("beta", index: 2).count.should eq(1)
      end
    end
  end
end
