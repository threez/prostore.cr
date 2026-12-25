module Prostore
  module Raft
    # Base class of the errors of a replicated database.
    class Error < Prostore::Error; end

    # Another writer had the lock for longer than the `busy_timeout`. Nothing was
    # written.
    class Locked < Error; end

    # There is no leader, or it cannot be reached, e.g. because this node has no
    # contact to the majority. Nothing was written.
    class Unavailable < Error; end

    # The transaction was rolled back, because another node wrote in the
    # meantime. That can happen when a transaction loses its lock, e.g. to a
    # change of leader. Nothing was written, so it is safe to try again.
    class Conflict < Error; end

    # There was no confirmation in time. The transaction may still take effect
    # later, so do not simply repeat it.
    class Uncertain < Error; end

    # A write that cannot be replicated. The message has the reason.
    class Unsupported < Error; end

    # The copy of this node differs from the others. The node stops.
    class Diverged < Error; end
  end
end
