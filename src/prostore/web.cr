require "http/server"
require "../prostore"
require "./web/handler"

module Prostore
  # Web interface to browse and edit the database (ADR-0023). Opt-in:
  #
  # ```
  # require "prostore"
  # require "prostore/web"
  #
  # Prostore::Web.serve(password: ENV["ADMIN_PASSWORD"], port: 8081)
  # ```
  #
  # Use `Web::Handler` to add it to an existing server.
  module Web
    # A server that has only the web interface, bound but not listening yet.
    #
    # `password: nil` turns the login off. The server is then only available from
    # this computer.
    def self.server(*, password : String?, host : String = "127.0.0.1", port : Int32 = 8081,
                    path : String = "/", conn : Connection? = nil, read_only : Bool = false,
                    session_ttl : Time::Span = 12.hours, title : String = "prostore") : HTTP::Server
      if password.nil? && !loopback?(host)
        raise Prostore::Error.new("Prostore::Web needs a password to listen on #{host}")
      end
      handler = Handler.new(password: password, path: path, conn: conn, read_only: read_only,
        session_ttl: session_ttl, title: title, local_only: password.nil?)
      server = HTTP::Server.new([handler] of HTTP::Handler)
      server.bind_tcp(host, port)
      server
    end

    # Start the web interface and block.
    def self.serve(*, password : String?, host : String = "127.0.0.1", port : Int32 = 8081,
                   path : String = "/", conn : Connection? = nil, read_only : Bool = false,
                   session_ttl : Time::Span = 12.hours, title : String = "prostore", io : IO = STDOUT) : Nil
      server = server(password: password, host: host, port: port, path: path, conn: conn,
        read_only: read_only, session_ttl: session_ttl, title: title)
      io.puts "prostore web listens on http://#{server.addresses.first}#{Handler.normalize_path(path)}/"
      server.listen
    end

    # :nodoc:
    def self.loopback?(host : String) : Bool
      host = host.strip("[]")
      host == "localhost" || host == "::1" || host.matches?(/\A127\.\d{1,3}\.\d{1,3}\.\d{1,3}\z/)
    end
  end
end
