require "deque"

module Prostore
  module Raft
    # :nodoc:
    # The write lock of the cluster, kept by the leader.
    #
    # It makes the nodes write one after the other, in the order they asked, so
    # that they do not have to repeat work. The correctness does not depend on
    # it: that comes from the version in each `Command`.
    class WriteLock
      # Whoever wants the lock, the first one has it.
      private class Entry
        getter token : UInt64
        getter signal = Channel(Nil).new(1)
        property seen : Time::Instant
        # The owner does not want the lock anymore.
        property? released = false

        def initialize(@token)
          @seen = Time.instant
        end
      end

      # An entry that was not heard of for *expiry* is dropped.
      def initialize(@expiry : Time::Span)
        @queue = Deque(Entry).new
        @mutex = Mutex.new
      end

      # Waits up to *wait* for the lock. If it returns `false`, the place in the
      # queue is kept for the next call with the same *token*.
      def acquire(token : UInt64, wait : Time::Span) : Bool
        deadline = Time.instant + wait
        loop do
          entry, first = enter(token)
          return true unless first
          now = Time.instant
          return false if now >= deadline
          # The first may never be heard of again
          pause = {deadline, first.seen + @expiry}.min - now
          select
          when entry.signal.receive
          when timeout({pause, 1.millisecond}.max)
          end
          return false if entry.released?
        end
      end

      # Tells that the owner of *token* is alive. Returns whether it has the lock.
      def renew(token : UInt64) : Bool
        @mutex.synchronize do
          drop_silent
          @queue.each { |entry| entry.seen = Time.instant if entry.token == token }
          @queue.first?.try(&.token) == token
        end
      end

      # Gives the lock, or the place in the queue, back.
      def release(token : UInt64) : Nil
        @mutex.synchronize do
          if index = @queue.index { |entry| entry.token == token }
            entry = @queue.delete_at(index)
            entry.released = true
            signal(entry)
          end
          signal_first
        end
      end

      # The own entry, and the first one if that is another.
      private def enter(token : UInt64) : {Entry, Entry?}
        @mutex.synchronize do
          drop_silent
          entry = @queue.find { |waiting| waiting.token == token }
          unless entry
            entry = Entry.new(token)
            @queue << entry
          end
          entry.seen = Time.instant
          first = @queue.first
          {entry, first.same?(entry) ? nil : first}
        end
      end

      private def drop_silent : Nil
        now = Time.instant
        before = @queue.size
        @queue.reject! { |entry| now - entry.seen > @expiry }
        signal_first if @queue.size < before
      end

      private def signal_first : Nil
        @queue.first?.try { |first| signal(first) }
      end

      private def signal(entry : Entry) : Nil
        select
        when entry.signal.send(nil)
        else # not picked up yet
        end
      end
    end
  end
end
