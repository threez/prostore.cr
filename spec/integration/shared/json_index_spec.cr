require "./spec_helper"

# JSON path indexes (ADR-0019).

private class JsonDoc < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :data, JSON::Any?
  json_index 1, :data, [:user, :email]
  json_index 2, :data, "it's.odd"

  query :by_email, ->(email : String) { where(Prostore::Q.json_eq(:data, [:user, :email], email)) }
end

private class JsonDocRenamed < Prostore::Model
  table_name "json_doc"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :data, JSON::Any?
  json_index 1, :data, [:user, :email], name: "json_doc_email"
  reserved_index 2
end

private def add_json(name : String, json : String?) : Nil
  doc = JsonDoc.new
  doc.name = name
  doc.data = json.try { |text| JSON.parse(text) }
  doc.save
end

private def json_names(path, value) : Array(String)
  JsonDoc.where(Prostore::Q.json_eq(:data, path, value)).order_by(:id).to_a.map(&.name)
end

BACKENDS.each do |backend|
  describe "#{backend.name}: json_index" do
    it "matches values by type at a path" do
      backend.with_connection do |conn|
        Prostore::Migration::Runner.migrate(conn, [JsonDoc] of Prostore::Model.class)
        add_json("a", %({"user": {"email": "a@x.test", "age": 42, "score": 1.5, "admin": true}}))
        add_json("b", %({"user": {"email": null, "age": "42"}, "it's.odd": "yes"}))
        add_json("c", nil)

        json_names([:user, :email], "a@x.test").should eq(["a"])
        json_names([:user, :age], 42).should eq(["a"])
        json_names([:user, :age], "42").should eq(["b"])
        json_names([:user, :score], 1.5).should eq(["a"])
        json_names([:user, :admin], true).should eq(["a"])
        json_names([:user, :admin], false).should be_empty
        json_names([:user, :email], nil).should eq(["b", "c"])
        json_names("it's.odd", "yes").should eq(["b"])
        JsonDoc.by_email("a@x.test").count.should eq(1)

        combined = Prostore::Q.any(
          Prostore::Q.json_eq(:data, [:user, :age], 42),
          Prostore::Q.eq(:name, "c"))
        JsonDoc.where(combined).limit(5).count.should eq(2)
      end
    end

    it "rejects keys that cannot be quoted" do
      backend.with_connection do |conn|
        Prostore::Migration::Runner.migrate(conn, [JsonDoc] of Prostore::Model.class)
        [%(a"b), "a\\b", ""].each do |key|
          expect_raises(Prostore::Error, /invalid JSON path key/) { json_names([key], "x") }
        end
        json_names(["') OR 1=1 --"], "x").should be_empty
      end
    end

    it "can be renamed, reserved and recreated after drift" do
      backend.with_connection do |conn|
        Prostore::Migration::Runner.migrate(conn, [JsonDoc] of Prostore::Model.class)
        add_json("a", %({"user": {"email": "a@x.test"}}))
        Prostore::Migration::Runner.migrate(conn, [JsonDocRenamed] of Prostore::Model.class)
        conn.adapter.introspect_table("json_doc").indexes.map(&.name).should eq(["json_doc_email"])

        conn.exec("DROP INDEX json_doc_email")
        Prostore::Migration::Runner.migrate(conn, [JsonDocRenamed] of Prostore::Model.class)
        conn.adapter.introspect_table("json_doc").indexes.map(&.name).should eq(["json_doc_email"])
      end
    end
  end
end
