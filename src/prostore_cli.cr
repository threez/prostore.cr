#!/usr/bin/env crystal
#
# Operator CLI for prostore. Usage:
#
#   prostore migrate status
#   prostore migrate abort <id>
#   prostore drift check
#   prostore backup <destination>
#   prostore browse
#   prostore web
#
# Requires DATABASE_URL environment variable. The hosting application must
# require the model classes before invoking this script — typically via a
# `require "./src/your_app"` entry that this script imports.

require "./prostore"
require "./prostore/tui/app"
require "./prostore/web"
require "option_parser"

USAGE = <<-USAGE
  Usage:
    prostore migrate status        Show migration history and outstanding drift
    prostore migrate abort <id>    Mark an in-progress migration as aborted
    prostore drift check           Dry-run drift detection
    prostore backup <destination>  Write a backup to <destination>
                                   Supports strftime tokens: %Y %m %d %H %M %S
    prostore browse                Launch interactive TUI database browser
    prostore web                   Serve the web interface. Options: --host HOST (127.0.0.1),
                                   --port PORT (8081), --read-only. The password is in
                                   PROSTORE_ADMIN_PASSWORD; without one, only this computer
                                   can use it
  USAGE

def die(msg : String) : NoReturn
  STDERR.puts msg
  exit 1
end

def serve_web(conn : Prostore::Connection, args : Array(String)) : Nil
  host, port, read_only = "127.0.0.1", 8081, false
  OptionParser.parse(args) do |parser|
    parser.on("--host HOST", "") { |value| host = value }
    parser.on("--port PORT", "") { |value| port = value.to_i? || die("expected a port number") }
    parser.on("--read-only", "") { read_only = true }
    parser.invalid_option { die(USAGE) }
    parser.missing_option { die(USAGE) }
    parser.unknown_args { |rest| die(USAGE) unless rest.empty? }
  end
  Prostore::Web.serve(password: ENV["PROSTORE_ADMIN_PASSWORD"]?, host: host, port: port, conn: conn, read_only: read_only)
end

url = ENV["DATABASE_URL"]? || die("DATABASE_URL is not set")
conn = Prostore::Connection.open(url)

failed = false

begin
  case ARGV[0]?
  when "migrate"
    case ARGV[1]?
    when "status"
      Prostore::Migration::CLI.status(conn)
    when "abort"
      id = ARGV[2]?.try(&.to_i64?) || die("expected integer migration id")
      Prostore::Migration::CLI.abort(conn, id)
    else
      die(USAGE)
    end
  when "drift"
    case ARGV[1]?
    when "check"
      Prostore::Migration::CLI.drift_check(conn)
    else
      die(USAGE)
    end
  when "backup"
    dest = ARGV[1]? || die(USAGE)
    path = Prostore::Backup.run(conn, dest)
    STDOUT.puts "Backup written to #{path}"
  when "browse"
    Prostore::TUI::App.run(conn)
  when "web"
    serve_web(conn, ARGV[1..])
  else
    die(USAGE)
  end
rescue ex : Prostore::Error
  STDERR.puts ex.message
  failed = true
ensure
  conn.close
end

exit 1 if failed
