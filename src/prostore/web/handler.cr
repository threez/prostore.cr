require "compress/gzip"
require "digest/sha256"
require "http/server/handler"
require "log"
require "../connection"
require "./api"
require "./backups"
require "./session"

module Prostore
  module Web
    # Serves the web interface below `path` and passes all other requests on.
    #
    # ```
    # HTTP::Server.new([Prostore::Web::Handler.new(password: ENV["ADMIN_PASSWORD"]), app])
    # ```
    class Handler
      include HTTP::Handler

      Log         = ::Log.for("prostore.web")
      COOKIE      = "prostore_admin"
      HEADER      = "X-Prostore-Admin"
      MAX_BODY    = 16 * 1024 * 1024
      PAGE        = {{ read_file("#{__DIR__}/index.html") }}
      PAGE_GZIP   = String.build { |io| Compress::Gzip::Writer.open(io, &.print(PAGE)) }
      PAGE_ETAG   = %("#{Digest::SHA256.hexdigest(PAGE)[0, 32]}")
      PAGE_POLICY = begin
        # Only the code that is part of the page may run.
        hashes = ->(tag : String) do
          PAGE.scan(/<#{tag}[^>]*>(.*?)<\/#{tag}>/m).map { |match| "'sha256-#{Digest::SHA256.base64digest(match[1])}'" }.join(' ')
        end
        "default-src 'none'; script-src #{hashes.call("script")}; style-src #{hashes.call("style")}; " \
        "connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
      end

      @sessions : Sessions?

      # :nodoc:
      def self.normalize_path(path : String) : String
        path = path.strip('/')
        path.empty? ? "" : "/#{path}"
      end

      # - `password`: `nil` turns the login off. Do that only if something else
      #   protects `path`.
      # - `conn`: by default `Prostore.default_connection`, looked up on use.
      # - `read_only`: refuse all changes.
      # - `session_ttl`: how long a session lasts without use.
      # - `secure_cookie`: by default only if a proxy reports HTTPS in
      #   `X-Forwarded-Proto`. Set it to true if the server itself uses TLS.
      # - `local_only`: refuse requests that address another host than this
      #   computer, which stops other web pages from using a server without login.
      def initialize(*, password : String?, path : String = "/admin", @conn : Connection? = nil,
                     @read_only : Bool = false, session_ttl : Time::Span = 12.hours,
                     @title : String = "prostore", @secure_cookie : Bool? = nil, @local_only : Bool = false)
        if password && password.blank?
          raise Prostore::Error.new("The password for Prostore::Web is empty. Use `password: nil` for no login.")
        end
        @path = Handler.normalize_path(path)
        @sessions = password.try { |secret| Sessions.new(secret, session_ttl) }
        @api = Api.new(-> { @conn || Prostore.default_connection }, @read_only)
        @backups = Backups.new(@title)
      end

      def call(context : HTTP::Server::Context) : Nil
        path = context.request.path
        if path == @path && !@path.empty?
          context.response.redirect("#{@path}/")
        elsif path == "#{@path}/"
          return if refuse_foreign_host(context)
          serve_page(context)
        elsif endpoint = path.lchop?("#{@path}/api/")
          return if refuse_foreign_host(context)
          serve_api(context, endpoint)
        else
          call_next(context)
        end
      end

      private def refuse_foreign_host(context) : Bool
        return false unless @local_only
        host = context.request.headers["Host"]?.to_s.sub(/:\d+\z/, "")
        return false if Web.loopback?(host)
        context.response.respond_with_status(HTTP::Status::FORBIDDEN, "Only available from this computer")
        true
      end

      private def serve_page(context) : Nil
        request, response = context.request, context.response
        unless request.method.in?("GET", "HEAD")
          return response.respond_with_status(HTTP::Status::METHOD_NOT_ALLOWED)
        end
        add_security_headers(response)
        response.headers["Content-Security-Policy"] = PAGE_POLICY
        response.headers["Cache-Control"] = "no-cache"
        response.headers["Vary"] = "Accept-Encoding"
        response.headers["ETag"] = PAGE_ETAG
        if request.headers["If-None-Match"]? == PAGE_ETAG
          response.status = HTTP::Status::NOT_MODIFIED
          return
        end
        response.content_type = "text/html; charset=utf-8"
        body = PAGE
        if request.headers["Accept-Encoding"]?.try(&.includes?("gzip"))
          response.headers["Content-Encoding"] = "gzip"
          body = PAGE_GZIP
        end
        response.content_length = body.bytesize
        response.print(body) unless request.method == "HEAD"
      end

      private def serve_api(context, endpoint : String) : Nil
        serve_api(context.request, context.response) { dispatch(context, endpoint) }
      end

      private def serve_api(request, response, & : -> String?) : Nil
        add_security_headers(response)
        response.headers["Cache-Control"] = "no-store"
        response.content_type = "application/json"
        body = yield
        body ? response.print(body) : (response.status = HTTP::Status::NO_CONTENT)
      rescue ex : Api::Failure
        fail(response, ex.status, ex.message.to_s, ex.fields)
      rescue ex : Browse::NotFound
        fail(response, HTTP::Status::NOT_FOUND, ex.message.to_s)
      rescue ex : SQLite3::Exception | PQ::PQError | Prostore::Error
        fail(response, HTTP::Status::UNPROCESSABLE_ENTITY, ex.message.to_s)
      rescue ex : IO::Error
        # The browser is gone.
        raise ex
      rescue ex
        Log.error(exception: ex) { "#{request.method} #{request.path}" }
        fail(response, HTTP::Status::INTERNAL_SERVER_ERROR, "Internal error. The log of the server has the details.")
      end

      private def dispatch(context, endpoint : String) : String?
        request = context.request
        # A page of another site cannot set this header.
        unless request.method == "GET" || request.headers[HEADER]?
          raise Api::Failure.new("The header #{HEADER} is missing", HTTP::Status::FORBIDDEN)
        end

        case {request.method, endpoint}
        when {"GET", "session"} then return session(context)
        when {"POST", "login"}  then return login(context)
        when {"POST", "logout"} then return logout(context)
        end
        raise Api::Failure.new("Not logged in", HTTP::Status::UNAUTHORIZED) unless logged_in?(request)

        case {request.method, endpoint}
        when {"GET", "export"}
          @api.export(request.query_params, context.response)
          return ""
        when {"POST", "backup"}
          ready = @backups.create(@conn || Prostore.default_connection)
          Log.info { "Backup created for #{remote_address(request)}" }
          return {id: ready.id, name: ready.name, size: ready.size}.to_json
        when {"GET", "backup"}
          send_backup(request.query_params["id"]? || "", context.response)
          return ""
        end
        @api.call(request.method, endpoint, request.query_params, request.method == "GET" ? nil : read_body(request))
      end

      private def send_backup(id : String, response) : Nil
        ready = @backups.find?(id) || raise Api::Failure.new("This backup does not exist any more", HTTP::Status::NOT_FOUND)
        File.open(ready.path) do |file|
          response.content_type = "application/octet-stream"
          response.headers["Content-Disposition"] = Api.attachment(ready.name)
          response.content_length = ready.size
          IO.copy(file, response)
          response.flush
        end
        @backups.discard(id)
      end

      private def session(context) : String
        {title: @title, login: !@sessions.nil?, loggedIn: logged_in?(context.request), readOnly: @read_only}.to_json
      end

      private def login(context) : String?
        sessions = @sessions || return
        password = read_body(context.request)["password"]?.try(&.as_s?) || ""
        case result = sessions.login(password, remote_address(context.request))
        in String
          set_cookie(context, result)
          nil
        in Time::Span
          seconds = result.total_seconds.ceil.to_i
          context.response.headers["Retry-After"] = seconds.to_s
          raise Api::Failure.new("Too many wrong passwords. Try again in #{seconds} s.", HTTP::Status::TOO_MANY_REQUESTS)
        in Nil
          Log.warn { "Wrong password from #{remote_address(context.request)}" }
          raise Api::Failure.new("Wrong password", HTTP::Status::UNAUTHORIZED)
        end
      end

      private def logout(context) : String?
        token(context.request).try { |value| @sessions.try(&.logout(value)) }
        set_cookie(context, "", expires: Time.unix(0))
        nil
      end

      private def logged_in?(request) : Bool
        sessions = @sessions || return true
        token(request).try { |value| sessions.valid?(value) } || false
      end

      private def token(request) : String?
        request.cookies[COOKIE]?.try(&.value)
      end

      private def set_cookie(context, value : String, expires : Time? = nil) : Nil
        secure = @secure_cookie
        secure = context.request.headers["X-Forwarded-Proto"]? == "https" if secure.nil?
        context.response.cookies << HTTP::Cookie.new(COOKIE, value, path: "#{@path}/", expires: expires,
          http_only: true, secure: secure, samesite: HTTP::Cookie::SameSite::Strict)
      end

      private def remote_address(request) : String
        address = request.remote_address
        address.is_a?(Socket::IPAddress) ? address.address : address.to_s
      end

      private def read_body(request) : Hash(String, JSON::Any)
        body = request.body || return {} of String => JSON::Any
        text = IO::Sized.new(body, MAX_BODY + 1).gets_to_end
        if text.bytesize > MAX_BODY
          raise Api::Failure.new("The request is larger than #{MAX_BODY.humanize_bytes}", HTTP::Status::PAYLOAD_TOO_LARGE)
        end
        return {} of String => JSON::Any if text.empty?
        JSON.parse(text).as_h? || raise Api::Failure.new("Expected a JSON object")
      rescue JSON::ParseException
        raise Api::Failure.new("The request is not valid JSON")
      end

      private def fail(response, status : HTTP::Status, message : String, fields : Hash(String, String)? = nil) : Nil
        response.status = status
        response.print({error: message.scrub, fields: fields}.to_json)
      end

      private def add_security_headers(response) : Nil
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Referrer-Policy"] = "no-referrer"
      end
    end
  end
end
