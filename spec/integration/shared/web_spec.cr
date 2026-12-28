require "./spec_helper"
require "csv"
require "../../../src/prostore/web"

# The JSON API of the web interface (ADR-0023).

enum WebState
  Open
  Done
end

enum WebTier
  Low
  High = 5
end

@[Flags]
enum WebPerms
  Read  = 1
  Admin = 8
end

private class WebOwner < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

private class WebItem < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :active, Bool
  field 4, :state, WebState, naming: :snake_case
  field 5, :tier, WebTier, as: :int
  field 6, :perms, WebPerms
  field 7, :count, Int32?
  field 8, :big, Int64?
  field 9, :ratio, Float64?
  field 10, :price, BigDecimal?
  field 11, :due, Time?
  field 12, :blob, Bytes?
  field 13, :token, UUID?
  field 14, :data, JSON::Any?
  field 15, :tags, Array(Int32)?
  field 16, :owner_id, Int64?
  foreign_key 1, [:owner_id], references: WebOwner
end

private class WebNote < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :body, String?
  field 4, :kind, WebState
  search_index 1, [:title, :body], language: :english
  search_index 2, [:title], name: "note_titles"
end

private class WebClient
  getter cookie : String? = nil
  getter! response : HTTP::Client::Response

  def initialize(@handler : Prostore::Web::Handler, @base = "/admin")
  end

  def request(method : String, path : String, body : String? = nil, headers = HTTP::Headers.new)
    headers["Cookie"] = cookie.to_s if cookie
    headers["X-Prostore-Admin"] ||= "1" unless headers.has_key?("Without")
    request = HTTP::Request.new(method, "#{@base}#{path}", headers, body)
    request.remote_address = Socket::IPAddress.new("192.0.2.1", 1234)
    io = IO::Memory.new
    response = HTTP::Server::Response.new(io)
    @handler.call(HTTP::Server::Context.new(request, response))
    response.close
    @response = result = HTTP::Client::Response.from_io(io.rewind, ignore_body: method == "HEAD")
    if set = result.cookies["prostore_admin"]?
      @cookie = "prostore_admin=#{set.value}"
    end
    result
  end

  def json(method : String, path : String, body = nil, status : Int32 = 200) : JSON::Any
    result = request(method, "/api/#{path}", body.try(&.to_json))
    fail "#{method} #{path}: #{result.status_code} #{result.body}" if result.status_code != status
    result.body.empty? ? JSON::Any.new(nil) : JSON.parse(result.body)
  end

  def login(password : String = "secret", status : Int32 = 204)
    json("POST", "login", {password: password}, status)
  end
end

private def web_client(**options) : WebClient
  WebClient.new(Prostore::Web::Handler.new(**{password: nil}.merge(options)))
end

private def with_items(backend, **options, &)
  backend.with_connection do |conn|
    Prostore.migrate(conn, [WebOwner, WebItem] of Prostore::Model.class)
    yield web_client(**options), conn
  end
end

ITEM = {
  "title" => "first", "active" => "true", "state" => "open", "tier" => "5", "perms" => "9",
} of String => String?

private def add_item(client, **values) : String
  row = ITEM.dup
  values.each { |name, value| row[name.to_s] = value }
  client.json("POST", "row?t=web_item", {values: row})["key"][0].as_s
end

BACKENDS.each do |backend|
  describe "#{backend.name}: web API" do
    it "writes every type so that the model can read it" do
      with_items(backend) do |client|
        owner = client.json("POST", "row?t=web_owner", {values: {name: "Ada"}})["key"][0].as_s
        id = add_item(client, count: "7", big: "9007199254740993", ratio: "0.5", price: "12345678901234567890.12",
          due: "2026-01-02T10:30", blob: "00ff", token: "5b5a9b5e-7e0c-4b0e-9c58-0f1c6d1f2a3b",
          data: %({"a": [1, 9007199254740993]}), tags: "[1, 2]", owner_id: owner)

        item = WebItem.find(id.to_i64)
        {item.title, item.active, item.state, item.tier, item.perms}
          .should eq({"first", true, WebState::Open, WebTier::High, WebPerms::Read | WebPerms::Admin})
        {item.count, item.big, item.ratio, item.price}
          .should eq({7, 9007199254740993, 0.5, BigDecimal.new("12345678901234567890.12")})
        item.due.should eq(Time.utc(2026, 1, 2, 10, 30))
        item.blob.should eq(Bytes[0, 255])
        item.token.to_s.should eq("5b5a9b5e-7e0c-4b0e-9c58-0f1c6d1f2a3b")
        item.data.try(&.["a"][1].as_i64).should eq(9007199254740993)
        item.tags.should eq([1, 2])
        item.owner_id.should eq(owner.to_i64)

        whole = add_item(client, price: "10").to_i64
        WebItem.where(price: BigDecimal.new(10)).pluck(:id, as: Int64).should eq([whole])

        # What is shown can be saved again as it is.
        shown = client.json("GET", "row?t=web_item&k=#{id}")
        shown["label"].should eq("first")
        shown["labels"].should eq(["Ada"])
        client.json("GET", "rows?t=web_item")["labels"].should eq([{owner => "Ada"}])
        values = shown["values"].as_h.reject("id")
        values["big"].should eq("9007199254740993")
        values["blob"].should eq("00ff")
        client.json("PATCH", "row?t=web_item&k=#{id}", {values: values}, 204)
        again = WebItem.find(id.to_i64)
        {again.active, again.due, again.blob, again.price, again.data, again.tags}
          .should eq({item.active, item.due, item.blob, item.price, item.data, item.tags})

        # Everything that can be NULL.
        nulls = %w[count big ratio price due blob token data tags owner_id].to_h { |name| {name, nil} }
        client.json("PATCH", "row?t=web_item&k=#{id}", {values: nulls.merge({"active" => "no"})}, 204)
        item = WebItem.find(id.to_i64)
        {item.active, item.due, item.data, item.tags, item.owner_id}.should eq({false, nil, nil, nil, nil})
      end
    end

    it "keeps fractions of a second" do
      with_items(backend) do |client|
        id = add_item(client, due: "2026-01-02 10:30:15.250")
        client.json("GET", "row?t=web_item&k=#{id}")["values"]["due"].as_s.should start_with("2026-01-02 10:30:15.25")
      end
    end

    it "reports all invalid values and writes nothing" do
      with_items(backend) do |client|
        id = add_item(client)
        bad = {
          title: nil, active: "maybe", state: "Open", tier: "1", perms: "2", count: "2147483648", big: "x", ratio: "1,5",
          price: "1.2.3", due: "tomorrow", blob: "abc", token: "5b5a", data: "{", tags: %(["a"]),
        }
        result = client.json("PATCH", "row?t=web_item&k=#{id}", {values: bad}, 422)
        result["fields"].as_h.keys.sort!.should eq(bad.keys.map(&.to_s).to_a.sort!)
        client.json("PATCH", "row?t=web_item&k=#{id}", {values: {id: "5"}}, 422)["fields"]["id"].as_s.should contain("key")
        WebItem.find(id.to_i64).title.should eq("first")
      end
    end

    it "reports errors of the database" do
      with_items(backend) do |client|
        client.json("POST", "row?t=web_item", {values: {title: "x"}}, 422)["error"].as_s.should match(/null/i)
        client.json("POST", "row?t=web_item", {values: ITEM.merge({"owner_id" => "99"})}, 422)["error"].as_s.should match(/foreign key/i)
      end
    end

    it "searches, sorts, filters and pages" do
      with_items(backend) do |client|
        owner = client.json("POST", "row?t=web_owner", {values: {name: "Ada"}})["key"][0].as_s
        55.times { |index| add_item(client, title: "item #{index}", count: (index % 7).to_s, owner_id: index < 3 ? owner : nil) }

        first = client.json("GET", "rows?t=web_item")
        {first["total"], first["rows"].size, first["rows"][0]["key"]}.should eq({55, 50, ["1"]})
        client.json("GET", "rows?t=web_item&page=2")["rows"].size.should eq(5)
        client.json("GET", "rows?t=web_item&page=99999999999")["rows"].size.should eq(50)

        title = first["columns"].as_a.index!("title")
        sorted = client.json("GET", "rows?t=web_item&sort=id&dir=desc")["rows"]
        sorted[0]["cells"][title].should eq("item 54")
        client.json("GET", "rows?t=web_item&q=ITEM+5")["total"].should eq(6)
        client.json("GET", "rows?t=web_item&fc=owner_id&fv=#{owner}")["total"].should eq(3)
        client.json("GET", "rows?t=web_item&fn=owner_id")["total"].should eq(52)
        client.json("GET", "rows?t=web_item&q=item&fc=owner_id&fv=#{owner}&fc=count&fv=2")["total"].should eq(1)
        client.json("GET", "count?t=web_item&fc=owner_id&fv=#{owner}")["count"].should eq(3)
      end
    end

    it "searches for the characters of a LIKE pattern" do
      with_items(backend) do |client|
        ["50%", "500", "a_b", "axb", "c\\d", "cd"].each { |title| add_item(client, title: title) }
        {"50%25" => "50%", "a_b" => "a_b", "c%5Cd" => "c\\d"}.each do |query, title|
          rows = client.json("GET", "rows?t=web_item&q=#{query}")
          titles = rows["rows"].as_a.map(&.["cells"][rows["columns"].as_a.index!("title")])
          titles.should eq([title])
        end
      end
    end

    it "searches with a full-text index" do
      backend.with_connection do |conn|
        Prostore.migrate(conn, [WebNote] of Prostore::Model.class)
        client = web_client
        [{"Moths", "A relay stops"}, {"Relays", "relays and a relay, relayed"}, {"Naming", nil}].each_with_index do |(title, body), index|
          client.json("POST", "row?t=web_note", {values: {title: title, body: body, kind: index == 1 ? "Done" : "Open"}})
        end
        indexes = client.json("GET", "table?t=web_note")["searchIndexes"].as_a
        indexes.map(&.["columns"]).should eq([["title", "body"], ["title"]])
        name = indexes[0]["name"].as_s

        keys = ->(query : String) { client.json("GET", "rows?t=web_note&#{query}")["rows"].as_a.map(&.["key"][0].as_s) }
        # The best match first, unless sorted.
        keys.call("index=#{name}&q=relay").should eq(["2", "1"])
        keys.call("index=#{name}&q=relay&sort=id").should eq(["1", "2"])
        keys.call("index=#{name}&q=relay&fc=kind&fv=Open").should eq(["1"])
        keys.call("index=#{name}&q=nam*").should eq(["3"])
        keys.call("index=note_titles&q=relays").should eq(["2"])
        keys.call("index=#{name}&q=%22a+relay%22+stops").should eq(["1"])
        keys.call("index=#{name}&q=%22%27)--").should be_empty
        client.json("GET", "count?t=web_note&index=#{name}&q=relay")["count"].should eq(2)
        client.json("GET", "rows?t=web_note&index=nope&q=relay", status: 400)
      end
    end

    it "filters by typed values" do
      with_items(backend) do |client|
        add_item(client, due: "2026-01-02", count: "3")
        add_item(client, active: "false", state: "done", tier: "0", perms: "1")
        {"active" => "false", "state" => "done", "tier" => "0", "perms" => "1"}.each do |column, value|
          client.json("GET", "rows?t=web_item&fc=#{column}&fv=#{value}")["rows"].as_a.map(&.["key"][0]).should eq(["2"])
        end
        {"active" => "yes", "due" => "2026-01-02 00:00", "count" => " 3 "}.each do |column, value|
          client.json("GET", "rows?t=web_item&fc=#{column}&fv=#{URI.encode_www_form(value)}")["rows"].as_a.map(&.["key"][0]).should eq(["1"])
        end
      end
    end

    it "exports the rows of a list as CSV" do
      with_items(backend) do |client|
        60.times { |index| add_item(client, title: index == 0 ? %(a "b", c\nd) : "", count: index.to_s) }
        client.json("GET", "export?t=nope", status: 404)
        response = client.request("GET", "/api/export?t=web_item&sort=count&dir=desc")
        response.headers["Content-Type"].should start_with("text/csv")
        response.headers["Content-Disposition"].should contain("web_item.csv")
        rows = CSV.parse(response.body)
        rows.size.should eq(61)
        title, count, owner = rows[0].index!("title"), rows[0].index!("count"), rows[0].index!("owner_id")
        {rows[1][count], rows[60][count], rows[60][title], rows[60][owner]}.should eq({"59", "0", %(a "b", c\nd), ""})
        response.body.lines[1].should contain(%(,"",))
        CSV.parse(client.request("GET", "/api/export?t=web_item&fc=count&fv=7").body).size.should eq(2)
      end
    end

    it "creates a backup to download once" do
      if backend.name == "postgres" && !Process.find_executable("pg_dump")
        pending! "pg_dump not in PATH"
      end
      with_items(backend, read_only: true, title: "My / app") do |client|
        client.request("POST", "/api/backup", headers: HTTP::Headers{"Without" => "1"}).status_code.should eq(403)
        ready = client.json("POST", "backup")
        ready["name"].as_s.should match(/\AMy-app-\d{8}-\d{6}\.(sqlite3|sql)\z/)
        response = client.request("GET", "/api/backup?id=#{ready["id"]}")
        response.headers["Content-Disposition"].should contain(ready["name"].as_s)
        response.body.bytesize.should eq(ready["size"].as_i)
        response.body.should contain(backend.name == "postgres" ? "CREATE TABLE" : "SQLite format 3")
        Dir.exists?(File.join(Dir.tempdir, "prostore-backup-#{ready["id"]}")).should be_false
        client.json("GET", "backup?id=#{ready["id"]}", status: 404)
      end
    end

    it "describes references in both directions" do
      with_items(backend) do |client|
        item = client.json("GET", "table?t=web_item")
        item["references"][0]["table"].should eq("web_owner")
        item["references"][0]["targetColumns"].should eq(["id"])
        kinds = item["columns"].as_a.to_h { |column| {column["name"].as_s, column["kind"].as_s} }
        kinds.should eq({
          "id" => "int", "title" => "string", "active" => "bool", "state" => "enum", "tier" => "enum", "perms" => "flags",
          "count" => "int", "big" => "int", "ratio" => "float", "price" => "decimal", "due" => "time", "blob" => "binary",
          "token" => "uuid", "data" => "json", "tags" => "json", "owner_id" => "int",
        })
        incoming = client.json("GET", "table?t=web_owner")["referencedBy"]
        {incoming[0]["table"], incoming[0]["columns"]}.should eq({"web_item", ["owner_id"]})
      end
    end

    it "deletes a record, and notices one that is gone" do
      with_items(backend) do |client|
        id = add_item(client)
        client.json("DELETE", "row?t=web_item&k=#{id}", status: 204)
        client.json("GET", "row?t=web_item&k=#{id}", status: 404)
        client.json("DELETE", "row?t=web_item&k=#{id}", status: 404)
        client.json("PATCH", "row?t=web_item&k=#{id}", {values: {title: "x"}}, 404)
      end
    end

    it "deletes several records, or none" do
      with_items(backend) do |client|
        ids = (1..4).map { add_item(client) }
        client.json("POST", "delete?t=web_item", {keys: [[ids[0]], [ids[2]], ["999"]]})["deleted"].should eq(2)
        client.json("GET", "rows?t=web_item")["rows"].as_a.map(&.["key"][0].as_s).should eq([ids[1], ids[3]])
        client.json("POST", "delete?t=web_item", {keys: [] of Array(String)})["deleted"].should eq(0)

        owners = %w[Ada Alan].map { |name| client.json("POST", "row?t=web_owner", {values: {name: name}})["key"][0].as_s }
        add_item(client, owner_id: owners[1])
        client.json("POST", "delete?t=web_owner", {keys: owners.map { |id| [id] }}, 422)
        client.json("GET", "count?t=web_owner")["count"].should eq(2)
      end
    end

    it "deletes as many records at once as it allows" do
      with_items(backend) do |client|
        id = add_item(client)
        limit = Prostore::Web::Api::MAX_DELETE
        keys = (1..limit).map { |number| [number == limit ? id : (number + 1000).to_s] }
        client.json("POST", "delete?t=web_item", {keys: keys})["deleted"].should eq(1)
        client.json("POST", "delete?t=web_item", {keys: keys + [["1"]]}, 400)
      end
    end

    it "refuses incomplete keys when deleting several records" do
      backend.with_connection do |conn|
        conn.exec("CREATE TABLE web_pair (a TEXT NOT NULL, b INTEGER NOT NULL, PRIMARY KEY (a, b))")
        client = web_client
        {"x", "y"}.each { |text| (1..2).each { |number| client.json("POST", "row?t=web_pair", {values: {a: text, b: number.to_s}}) } }
        client.json("POST", "delete?t=web_pair", {keys: [["x"]]}, 400)
        client.json("POST", "delete?t=web_pair", {keys: [["x", nil]]}, 400)
        client.json("POST", "delete?t=web_pair", {keys: ["x"]}, 400)
        client.json("POST", "delete?t=web_pair", {values: [["x", "1"]]}, 400)
        client.json("POST", "delete?t=web_pair", {keys: [["x", "1"], ["y", "2"]]})["deleted"].should eq(2)
        client.json("GET", "rows?t=web_pair")["rows"].as_a.map(&.["key"]).should eq([["x", "2"], ["y", "1"]])
      end
    end

    it "uses all columns of a key, with any characters" do
      backend.with_connection do |conn|
        conn.exec(%(CREATE TABLE "web pair" (a TEXT NOT NULL, b INTEGER NOT NULL, note TEXT, PRIMARY KEY (a, b))))
        client = web_client
        ["x/y, ?&ü%", "", "x"].each do |text|
          (1..2).each { |number| client.json("POST", "row?t=web+pair", {values: {a: text, b: number.to_s, note: "old"}})["key"].should eq([text, number.to_s]) }
          key = URI::Params.build { |form| form.add("t", "web pair"); form.add("k", text); form.add("k", "2") }
          client.json("PATCH", "row?#{key}", {values: {note: text}}, 204)
          client.json("GET", "row?#{key}")["values"]["note"].should eq(text)
        end
        backend.query_one(conn, %(SELECT COUNT(*) FROM "web pair" WHERE note = 'old'), as: Int64).should eq(3)
        client.json("DELETE", "row?t=web+pair&k=x", status: 400)
      end
    end

    it "shows tables that prostore does not manage" do
      backend.with_connection do |conn|
        conn.exec("CREATE TABLE web_plain (a INTEGER, d DATE, t TEXT)")
        client = web_client
        client.json("POST", "row?t=web_plain", {values: {a: "1", d: "2026-01-02", t: ""}})["key"].as_a.should be_empty
        rows = client.json("GET", "rows?t=web_plain")["rows"]
        rows[0]["key"].raw.should be_nil
        rows[0]["cells"][1].as_s.should start_with("2026-01-02")
        client.json("GET", "row?t=web_plain", status: 400)
        client.json("GET", "status")["managed"].should be_false
      end
    end

    it "cuts long values in lists only" do
      with_items(backend) do |client|
        id = add_item(client, title: "ü" * 500)
        client.json("GET", "rows?t=web_item")["rows"][0]["cells"].as_a.find!(&.as_h?)["cut"].as_s.size.should eq(200)
        client.json("GET", "row?t=web_item&k=#{id}")["values"]["title"].as_s.size.should eq(500)
      end
    end

    it "refuses unknown names" do
      with_items(backend) do |client|
        client.json("GET", "rows?t=nope", status: 404)
        client.json("GET", "nope", status: 404)
        client.json("GET", %(rows?t=web_item&sort=id"--), status: 400)
        client.json("GET", "rows?t=web_item&fc=nope&fv=1", status: 400)
        client.json("POST", "row?t=web_item", {values: {"id\"--" => "1"}}, 400)
        client.json("POST", "row?t=web_item", {values: {title: 5}}, 400)
      end
    end

    it "does not change prostore's own tables" do
      with_items(backend) do |client|
        client.json("GET", "tables").as_a.find!(&.["name"].== "prostore_meta")["system"].should be_true
        client.json("GET", "rows?t=prostore_meta")["total"].as_i.should be > 0
        client.json("POST", "row?t=prostore_meta", {values: {key: "a"}}, 403)
        client.json("DELETE", "row?t=prostore_meta&k=internal_version", status: 403)
        client.json("POST", "delete?t=prostore_meta", {keys: [["internal_version"]]}, 403)
      end
    end

    it "can be read-only" do
      with_items(backend, read_only: true) do |client|
        client.json("GET", "rows?t=web_item")["total"].should eq(0)
        client.json("GET", "table?t=web_item")["writable"].should be_false
        client.json("POST", "row?t=web_item", {values: ITEM}, 403)
        client.json("PATCH", "row?t=web_item&k=1", {values: ITEM}, 403)
        client.json("DELETE", "row?t=web_item&k=1", status: 403)
        client.json("POST", "delete?t=web_item", {keys: [["1"]]}, 403)
      end
    end

    it "shows migrations and drift" do
      with_items(backend) do |client, conn|
        status = client.json("GET", "status")
        status["migrations"][0]["status"].should eq("complete")
        status["migrations"][0]["steps"][0]["kind"].as_s.should_not be_empty
        status["drift"]["repairs"].as_a.should be_empty
        conn.exec("ALTER TABLE web_owner RENAME COLUMN name TO other")
        client.json("GET", "status")["drift"]["repairs"].should eq(["Rename column web_owner.other back to name"])
        conn.exec("DROP TABLE web_item")
        client.json("GET", "status")["drift"]["error"].as_s.should contain("web_item")
      end
    end
  end
end
