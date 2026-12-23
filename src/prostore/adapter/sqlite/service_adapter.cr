require "./adapter"

module Prostore
  module Adapter
    module SQLite
      # SQLite behind a *service* (the freebsd.cr `freebsd-sqlite` crystal-db
      # driver): the service owns the database, sets WAL and foreign keys
      # itself and never runs `PRAGMA`, `ATTACH` or `VACUUM` for a client.
      #
      # So this adapter differs from `Adapter` in what it does not do:
      #
      # * no per-connection `PRAGMA` (the service does that);
      # * no schema introspection and no backup (both need `PRAGMA` or
      #   `VACUUM`): migrate with a direct connection (or in the service
      #   process) and use the service for CRUD.
      class ServiceAdapter < Adapter
        def initialize(@db : DB::Database)
          super(@db)
        end

        def session_setup(conn : DB::Connection) : Nil
        end

        def introspect_table_names(executor : Executor = @db) : Array(String)
          unsupported("schema introspection")
        end

        def introspect_table(name : String, executor : Executor = @db) : LiveTable
          unsupported("schema introspection")
        end

        def backup(dest : String) : Nil
          unsupported("backup")
        end

        private def unsupported(what : String) : NoReturn
          raise Prostore::Error.new(
            "#{what} is not available through the SQLite service (it never runs PRAGMA/VACUUM for a client): " \
            "migrate with a direct connection or in the service process")
        end
      end
    end
  end
end
