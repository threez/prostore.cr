require "../spec_helper"
require "../../src/prostore/web"

private alias Handler = Prostore::Web::Handler

private def call(handler, method, path, body = nil, headers = {} of String => String)
  all = HTTP::Headers{"X-Prostore-Admin" => "1"}
  headers.each { |name, value| value.empty? ? all.delete(name) : (all[name] = value) }
  io = IO::Memory.new
  response = HTTP::Server::Response.new(io)
  handler.call(HTTP::Server::Context.new(HTTP::Request.new(method, path, all, body), response))
  response.close
  HTTP::Client::Response.from_io(io.rewind)
end

private def log_in(handler, password = "secret", headers = {} of String => String)
  call(handler, "POST", "/admin/api/login", {password: password}.to_json, headers)
end

private def with_backups(keep = 1.minute, &)
  conn = Prostore::Connection.open("sqlite3::memory:")
  backups = Prostore::Web::Backups.new("t", keep)
  yield backups, conn
ensure
  backups.try(&.discard)
  begin
    conn.try(&.close)
  rescue SQLite3::Exception
    # The driver raises the error of a failed statement again.
  end
end

describe Prostore::Web do
  describe Prostore::Web::Backups do
    it "keeps one backup, which only its owner can read" do
      with_backups do |backups, conn|
        first = backups.create(conn)
        File.info(File.dirname(first.path)).permissions.value.should eq(0o700)
        second = backups.create(conn)
        File.exists?(first.path).should be_false
        backups.find?(first.id).should be_nil
        backups.find?(second.id).should eq(second)
      end
    end

    it "deletes a backup that nobody fetches" do
      with_backups(20.milliseconds) do |backups, conn|
        ready = backups.create(conn)
        sleep 100.milliseconds
        backups.find?(ready.id).should be_nil
        File.exists?(ready.path).should be_false
      end
    end

    it "leaves nothing behind after an error" do
      with_backups do |backups, conn|
        before = Dir.glob(File.join(Dir.tempdir, "prostore-backup-*")).size
        conn.exec("BEGIN") # `VACUUM` is refused in a transaction
        expect_raises(Exception) { backups.create(conn) }
        Dir.glob(File.join(Dir.tempdir, "prostore-backup-*")).size.should eq(before)
      end
    end
  end

  describe Prostore::Web::Handler do
    it "serves the page below its path and passes everything else on" do
      handler = Handler.new(password: "secret")
      handler.next = HTTP::Handler::HandlerProc.new(&.response.print("app"))
      ["/", "/administrator", "/adm", "/admin/other"].each { |path| call(handler, "GET", path).body.should eq("app") }
      call(handler, "GET", "/admin").headers["Location"].should eq("/admin/")

      page = call(handler, "GET", "/admin/")
      page.body.should contain("<title>")
      policy = page.headers["Content-Security-Policy"]
      policy.should contain("default-src 'none'; script-src 'sha256-")
      policy.should_not contain("unsafe")
      page.headers["X-Frame-Options"].should eq("DENY")
      call(handler, "GET", "/admin/", headers: {"If-None-Match" => page.headers["ETag"]}).status_code.should eq(304)
      call(handler, "GET", "/admin/", headers: {"Accept-Encoding" => "gzip"}).body.should eq(page.body)
      call(handler, "POST", "/admin/").status_code.should eq(405)
    end

    it "has a page that loads nothing from elsewhere" do
      Handler::PAGE.should_not match(/<(script|link|img)[^>]*\s(src|href)=/)
    end

    it "can be mounted at the root" do
      handler = Handler.new(password: "secret", path: "/")
      call(handler, "GET", "/").body.should contain("<title>")
      call(handler, "GET", "/api/session").status_code.should eq(200)
      call(handler, "GET", "/other").status_code.should eq(404)
    end

    it "needs a login" do
      handler = Handler.new(password: "secret")
      %w[tables table?t=x rows?t=x status export?t=x backup?id=x nope].each { |path| call(handler, "GET", "/admin/api/#{path}").status_code.should eq(401) }
      call(handler, "DELETE", "/admin/api/row?t=x").status_code.should eq(401)
      ["", "Secret", "secret "].each { |password| log_in(handler, password).status_code.should eq(401) }
      call(handler, "POST", "/admin/api/login", "[]").status_code.should eq(400)

      response = log_in(handler)
      response.status_code.should eq(204)
      cookie = response.headers["Set-Cookie"]
      cookie.should contain("path=/admin/; HttpOnly; SameSite=Strict")
      cookie.should_not contain("Secure")
      own = {"Cookie" => cookie.split(';').first}
      JSON.parse(call(handler, "GET", "/admin/api/session", headers: own).body)["loggedIn"].should be_true
      call(handler, "GET", "/admin/api/session", headers: {"Cookie" => "prostore_admin=x"}).body.should contain(%("loggedIn":false))

      call(handler, "POST", "/admin/api/logout", headers: own).status_code.should eq(204)
      call(handler, "GET", "/admin/api/session", headers: own).body.should contain(%("loggedIn":false))
    end

    it "marks the cookie as secure behind HTTPS" do
      handler = Handler.new(password: "secret")
      log_in(handler, headers: {"X-Forwarded-Proto" => "https"}).headers["Set-Cookie"].should contain("Secure")
      log_in(Handler.new(password: "secret", secure_cookie: true)).headers["Set-Cookie"].should contain("Secure")
    end

    it "refuses changes without its header" do
      handler = Handler.new(password: nil)
      call(handler, "DELETE", "/admin/api/row?t=x&k=1", headers: {"X-Prostore-Admin" => ""}).status_code.should eq(403)
    end

    it "refuses an empty password and too large requests" do
      expect_raises(Prostore::Error, /password .* is empty/) { Handler.new(password: "") }
      call(Handler.new(password: "x"), "POST", "/admin/api/login", " " * (Handler::MAX_BODY + 1)).status_code.should eq(413)
    end

    it "answers only to local names if it is local" do
      handler = Handler.new(password: nil, local_only: true)
      ["localhost:8081", "127.0.0.1", "[::1]:8081"].each do |host|
        call(handler, "GET", "/admin/api/session", headers: {"Host" => host}).status_code.should eq(200)
      end
      ["evil.example", "127.0.0.1.evil.example:8081", ""].each do |host|
        call(handler, "GET", "/admin/api/session", headers: {"Host" => host}).status_code.should eq(403)
      end
    end
  end

  describe Prostore::Web::Sessions do
    it "ends sessions that are not used" do
      now = Time.instant
      sessions = Prostore::Web::Sessions.new("secret", 1.hour, -> { now })
      token = sessions.login("secret", "a").as(String)
      2.times do
        now += 50.minutes
        sessions.valid?(token).should be_true
      end
      now += 61.minutes
      sessions.valid?(token).should be_false
    end

    it "makes an address wait after wrong passwords" do
      now = Time.instant
      sessions = Prostore::Web::Sessions.new("secret", 1.hour, -> { now })
      5.times { sessions.login("x", "a").should be_nil }
      # Also with the right password, otherwise guessing could go on.
      sessions.login("secret", "a").should eq(1.second)
      sessions.login("secret", "b").should be_a(String)
      now += 1.second
      sessions.login("x", "a").should be_nil
      sessions.login("x", "a").should eq(2.seconds)
      20.times { now += 5.minutes; sessions.login("x", "a").should be_nil }
      sessions.login("x", "a").should eq(5.minutes)
      now += 5.minutes
      sessions.login("secret", "a").should be_a(String)
      sessions.login("x", "a").should be_nil
    end
  end

  it "needs a password to be reachable from elsewhere" do
    expect_raises(Prostore::Error, /needs a password/) { Prostore::Web.server(password: nil, host: "0.0.0.0", port: 0) }
    server = Prostore::Web.server(password: nil, port: 0)
    spawn { server.listen }
    begin
      address = server.addresses.first.as(Socket::IPAddress)
      HTTP::Client.get("http://127.0.0.1:#{address.port}/").status_code.should eq(200)
      HTTP::Client.get("http://127.0.0.1:#{address.port}/", HTTP::Headers{"Host" => "evil.example"}).status_code.should eq(403)
    ensure
      server.close
    end
  end
end
