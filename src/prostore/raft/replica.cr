require "./copy"
require "./write_lock"

module Prostore
  module Raft
    # :nodoc:
    # Connects the copy of this node with the others: asks the leader for the
    # write lock and sends it the transactions, and does the leader's part.
    class Replica
      LOGGER = ::Log.for("prostore.raft")
      FORMAT = IO::ByteFormat::BigEndian

      # What a node can ask the leader for.
      enum Request : UInt8
        Lock
        Renew
        Unlock
        Commit
        Version
      end

      # How long one request waits for the lock. After that it is repeated, so that
      # the loss of the leader gets noticed.
      LOCK_POLL = 1.second
      # How long the leader has for anything else.
      ANSWER_TIME = 3.seconds
      # Pause while there is no leader.
      ELECTION_PAUSE = 20.milliseconds

      # Whether a command may have reached a leader. Shared by two fibers.
      private class Attempt
        property? sent = false
        # Receives once there is no point in waiting any longer.
        getter stopped = Channel(Nil).new(1)
      end

      getter copy : Copy
      getter node : ::Raft::Node

      def initialize(@node, @copy, @lock_wait : Time::Span, @commit_wait : Time::Span, @lock_expiry : Time::Span)
        @mutex = Mutex.new
        @held = Set(UInt64).new
        @lock = WriteLock.new(@lock_expiry)
        @lock_term = 0_u64
        @closed = false
        @node.on_request { |_from, data| answer(IO::Memory.new(data, writable: false)) }
      end

      def start : Nil
        @node.start
        spawn(name: "prostore-raft-renew") { renew_locks }
      end

      # Waiting writers get an error, as long as their connections are still open.
      def stop : Nil
        @closed = true
        @node.stop
      end

      # ---- every node ------------------------------------------------------------

      # Waits for the write lock and for the data of the writer before. Returns the
      # token to give it back with, which is also the ID of the command.
      def acquire : UInt64
        token = Random::Secure.rand(UInt64)
        started = Time.instant
        busy = false
        # The absence of a leader is normally over soon, so it is not worth an error
        # even if the application does not want to wait for other writers.
        while Time.instant - started < (busy ? @lock_wait : {@lock_wait, ANSWER_TIME}.max)
          wait = (@lock_wait - (Time.instant - started)).clamp(Time::Span.zero, LOCK_POLL)
          reply = ask(Request::Lock, wait + ANSWER_TIME) do |io|
            io.write_bytes(token, FORMAT)
            io.write_bytes(wait.total_milliseconds.to_i, FORMAT)
          end
          busy = !reply.nil?
          next if reply.nil? || reply.empty?

          @mutex.synchronize { @held << token }
          version = FORMAT.decode(UInt64, reply)
          return token if @copy.wait_for(version, ANSWER_TIME)
          release(token)
          raise Unavailable.new("This node does not receive the changes of the others")
        end
        release(token)
        raise Locked.new("database is locked: other transactions kept the write lock for #{@lock_wait}") if busy
        raise Unavailable.new("Cannot write: there is no contact to a leader")
      end

      # Gives the lock back without a commit.
      def release(token : UInt64) : Nil
        forget(token)
        return if @closed
        spawn do
          ask(Request::Unlock, ANSWER_TIME) { |io| io.write_bytes(token, FORMAT) }
        rescue Unavailable
          # stopped, so the lock expires
        end
      end

      private def forget(token : UInt64) : Nil
        @mutex.synchronize { @held.delete(token) }
      end

      # Has the open transaction of *connection* committed by all nodes. If this
      # raises, it was not, and must be rolled back.
      #
      # Only the own copy tells the result, whatever the leader answers. So the
      # command can be sent again, possibly to another leader: it takes effect once.
      def commit(connection : ReplicatedConnection, command : Command) : Nil
        data = command.to_slice
        if data.size > ::Raft::Node::MAX_COMMAND_SIZE - 1024
          raise Unsupported.new("The transaction has #{data.size} bytes of changes, more than can be replicated. Split it up")
        end

        pending = @copy.expect(command, connection)
        attempt = Attempt.new
        deadline = Time.instant + @commit_wait
        spawn { send_command(data, deadline, attempt) }

        committed = select
        when result = pending.result.receive?
          result
        when attempt.stopped.receive
          nil
        when timeout(@commit_wait)
          nil
        end
        committed = pending.result.receive? if committed.nil? && !@copy.withdraw(command)

        case committed
        when true
        when false
          raise Conflict.new("Another node wrote in the meantime. The transaction was rolled back and can be repeated")
        else
          raise Unavailable.new(@node.error ? not_running : "Cannot write: there is no contact to a leader") unless attempt.sent?
          raise Uncertain.new("There was no confirmation within #{@commit_wait}. The transaction may still take effect")
        end
      ensure
        forget(command.id)
      end

      private def send_command(data : Bytes, deadline : Time::Instant, attempt : Attempt) : Nil
        while (remaining = deadline - Time.instant) > Time::Span.zero
          sent_before = attempt.sent?
          attempt.sent = true
          begin
            @node.request(request(Request::Commit, &.write(data)), {remaining, ANSWER_TIME}.min)
            return
          rescue ::Raft::Error::NotLeader
            # The only case in which this attempt certainly had no effect
            attempt.sent = sent_before
            sleep ELECTION_PAUSE
          rescue ::Raft::Error::Shutdown
            attempt.stopped.send(nil)
            return
          rescue ex : ::Raft::Error
            LOGGER.debug { "Commit is repeated: #{ex.message}" }
            sleep ELECTION_PAUSE
          end
        end
      end

      # The version of the leader, which has all confirmed transactions.
      def latest_version(time : Time::Span) : UInt64
        deadline = Time.instant + time
        while (remaining = deadline - Time.instant) > Time::Span.zero
          if reply = ask(Request::Version, {remaining, ANSWER_TIME}.min) { }
            return FORMAT.decode(UInt64, reply)
          end
        end
        raise Unavailable.new("There is no contact to a leader")
      end

      # Returns `nil` if the leader is unknown or did not answer.
      private def ask(kind : Request, time : Time::Span, & : IO ->) : Bytes?
        @node.request(request(kind) { |io| yield io }, time)
      rescue ex : ::Raft::Error::Shutdown
        raise Unavailable.new(not_running, cause: ex)
      rescue ex : ::Raft::Error
        LOGGER.debug { "#{kind} failed: #{ex.message}" }
        sleep ELECTION_PAUSE
        nil
      end

      private def not_running : String
        (error = @node.error) ? "This node has stopped because of an error: #{error.message}" : "This node is not running"
      end

      private def request(kind : Request, & : IO ->) : Bytes
        io = IO::Memory.new
        io.write_byte(kind.value)
        yield io
        io.to_slice
      end

      # Transactions can take longer than the expiry of the lock.
      private def renew_locks : Nil
        until @closed
          sleep @lock_expiry / 3
          @mutex.synchronize { @held.to_a }.each do |token|
            spawn { ask(Request::Renew, @lock_expiry / 3) { |io| io.write_bytes(token, FORMAT) } rescue nil }
          end
        end
      end

      # ---- the leader ------------------------------------------------------------

      private def answer(io : IO::Memory) : Bytes
        case Request.from_value(io.read_bytes(UInt8))
        in .lock?
          token = io.read_bytes(UInt64, FORMAT)
          wait = io.read_bytes(Int32, FORMAT).milliseconds
          lock.acquire(token, wait) ? encode(@copy.version) : Bytes.empty
        in .renew?
          @lock.renew(io.read_bytes(UInt64, FORMAT))
          Bytes.empty
        in .unlock?
          @lock.release(io.read_bytes(UInt64, FORMAT))
          Bytes.empty
        in .commit?
          propose(io.to_slice[io.pos..])
        in .version?
          confirm_leadership
          encode(@copy.version)
        end
      rescue ex : ::Raft::Error::NotLeader
        # Would mean that nothing has happened
        raise Error.new("Lost the leadership", cause: ex)
      end

      private def propose(data : Bytes) : Bytes
        @node.propose(data, timeout: @commit_wait)
      ensure
        @lock.release(Command.from_slice(data).id)
      end

      private def encode(version : UInt64) : Bytes
        bytes = Bytes.new(8)
        FORMAT.encode(version, bytes)
        bytes
      end

      # The lock of the current term. A new leader must first have everything that
      # its predecessor confirmed.
      private def lock : WriteLock
        term = @node.metrics.term
        return @lock if @lock_term == term
        confirm_leadership
        @mutex.synchronize do
          unless @lock_term == term
            @lock = WriteLock.new(@lock_expiry)
            @lock_term = term
          end
          @lock
        end
      end

      private def confirm_leadership : Nil
        @node.read(Bytes.empty, timeout: ANSWER_TIME)
      end
    end
  end
end
