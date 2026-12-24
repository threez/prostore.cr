require "crypto/subtle"
require "digest/sha256"
require "random/secure"

module Prostore
  module Web
    # Logins of the web interface. Sessions are kept in memory, so a restart ends
    # them, and each process has its own.
    class Sessions
      # Failed logins that are free of a wait.
      FREE_ATTEMPTS = 5
      MAX_WAIT      = 5.minutes
      MAX_SESSIONS  =   1000
      MAX_ADDRESSES = 10_000

      private record Failures, count : Int32, blocked_until : Time::Instant, last : Time::Instant

      @digest : Bytes

      def initialize(password : String, @ttl : Time::Span, @clock : -> Time::Instant = -> { Time.instant })
        @digest = Digest::SHA256.digest(password)
        @sessions = {} of String => Time::Instant
        @failures = {} of String => Failures
        @lock = Mutex.new
      end

      # The token of a new session, nil if the password is wrong, or the time to
      # wait if there were too many wrong ones from this address.
      def login(password : String, address : String) : String | Time::Span?
        # Digests have the same length, so the comparison does not reveal it.
        correct = Crypto::Subtle.constant_time_compare(@digest, Digest::SHA256.digest(password))
        @lock.synchronize do
          now = @clock.call
          failures = @failures[address]?
          if failures && failures.blocked_until > now
            return failures.blocked_until - now
          end
          unless correct
            add_failure(address, failures, now)
            return
          end
          @failures.delete(address)
          @sessions.reject! { |_, expires| expires <= now }
          @sessions.shift? if @sessions.size >= MAX_SESSIONS
          token = Random::Secure.urlsafe_base64(32)
          @sessions[token] = now + @ttl
          token
        end
      end

      # Whether the session exists. Using it extends it.
      def valid?(token : String) : Bool
        @lock.synchronize do
          now = @clock.call
          expires = @sessions[token]?
          return false if expires.nil?
          if expires <= now
            @sessions.delete(token)
            return false
          end
          @sessions[token] = now + @ttl
          true
        end
      end

      def logout(token : String) : Nil
        @lock.synchronize { @sessions.delete(token) }
      end

      private def add_failure(address : String, failures : Failures?, now : Time::Instant) : Nil
        # Forgotten after a while without attempts.
        failures = nil if failures && now - failures.last > MAX_WAIT * 2
        count = (failures.try(&.count) || 0) + 1
        wait = count < FREE_ATTEMPTS ? Time::Span.zero : Math.min(2.0 ** Math.min(count - FREE_ATTEMPTS, 20), MAX_WAIT.total_seconds).seconds
        # Insert at the end, so that the first one is the oldest.
        @failures.delete(address)
        @failures.shift? if @failures.size >= MAX_ADDRESSES
        @failures[address] = Failures.new(count, now + wait, now)
      end
    end
  end
end
