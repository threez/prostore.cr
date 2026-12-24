require "file_utils"
require "random/secure"
require "../backup"

module Prostore
  module Web
    # Backups on their way to the browser. Creating one and fetching it are two
    # requests, so that the page can show an error, for example of `pg_dump`.
    #
    # There is at most one. It is deleted when it was fetched, when the next one is
    # created, or after `KEEP`.
    class Backups
      KEEP = 10.minutes

      class Busy < Prostore::Error
      end

      record Ready, id : String, name : String, path : String, size : Int64

      @ready : Ready?
      @busy = false

      def initialize(@title : String, @keep : Time::Span = KEEP)
        @lock = Mutex.new
      end

      def create(connection : Connection) : Ready
        @lock.synchronize do
          raise Busy.new("Another backup is being created. Try again when it is done.") if @busy
          @busy = true
        end
        begin
          discard
          ready = write(connection)
          @lock.synchronize { @ready = ready }
          spawn do
            sleep @keep
            discard(ready.id)
          end
          ready
        ensure
          @lock.synchronize { @busy = false }
        end
      end

      def find?(id : String) : Ready?
        @lock.synchronize { @ready.try { |ready| ready if ready.id == id } }
      end

      # Delete the backup, or any if there is no `id`.
      def discard(id : String? = nil) : Nil
        ready = @lock.synchronize do
          found = @ready
          return if found.nil? || (id && found.id != id)
          @ready = nil
          found
        end
        FileUtils.rm_rf(File.dirname(ready.path))
      end

      private def write(connection : Connection) : Ready
        id = Random::Secure.hex(16)
        # Nobody else on this computer may read it.
        directory = File.join(Dir.tempdir, "prostore-backup-#{id}")
        Dir.mkdir(directory, 0o700)
        begin
          extension = connection.adapter.is_a?(Adapter::SQLite::Adapter) ? "sqlite3" : "sql"
          name = "#{@title.gsub(/[^A-Za-z0-9_-]+/, "-").strip('-').presence || "prostore"}-#{Time.utc.to_s("%Y%m%d-%H%M%S")}.#{extension}"
          path = File.join(directory, name)
          connection.adapter.backup(path)
          Ready.new(id, name, path, File.size(path))
        rescue ex
          FileUtils.rm_rf(directory)
          raise ex
        end
      end
    end
  end
end
