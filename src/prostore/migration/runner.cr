require "digest/sha256"
require "../connection"
require "../schema"
require "../diff/engine"
require "../diff/validator"
require "../drift/schema_table"
require "../drift/detector"
require "../query/analyzer"
require "../steps/planner"
require "../steps/executor"
require "../steps/codec"
require "./bookkeeping"
require "./internal"
require "./state"
require "./lease"

module Prostore
  module Migration
    # The migration runner (ADR-0009).
    #
    # Boot sequence:
    #   1. ensure_tables — bookkeeping schema present
    #   2. compute target fingerprint over the model registry
    #   3. is there an unfinished migration, or a difference between the models
    #      and the database? If not, stop.
    #   4. take the planning lock (`exclusive_transaction`) and look again:
    #      - unfinished migration: verify target_hash matches; claim it.
    #      - otherwise: validate, diff, plan, insert migration and steps, claim.
    #   5. for each pending step in ordinal order:
    #         mark_step_running → execute, renew lease, mark_step_complete in
    #         one transaction
    #   6. mark_migration_complete; release lease
    #
    # Plan-at-start (ADR-0009 invariant 2): step list is persisted before any
    # DDL runs. Resume reads the steps and continues from the first non-
    # complete one — the model is NOT consulted to recompute on resume.
    #
    # Schema-fingerprint enforcement (invariant 4): if the current model's
    # target hash doesn't match an in-progress migration's target_hash, the
    # runner refuses to start. Operator must either wait, abort, or fix the
    # version skew.
    class Runner
      def self.migrate(conn : Connection,
                       models : Array(Prostore::Model.class) = Prostore.models,
                       runner_id : String = Lease.runner_id) : Nil
        new(conn, models, runner_id).run
      end

      def initialize(@conn : Connection,
                     @models : Array(Prostore::Model.class),
                     @runner_id : String = Lease.runner_id)
      end

      def run : Nil
        if @conn.in_transaction?
          raise Prostore::Error.new("Cannot migrate inside a transaction: every step commits on its own")
        end

        @conn.with_connection do |db_conn|
          prepare_bookkeeping(db_conn)

          # ADR-0006 strict mode: every named query's filtered/sorted field
          # must have an index. Validated up front for every model in the set
          # so the runner doesn't proceed against a configuration the planner
          # can't execute reliably.
          @models.each do |model|
            Query::Analyzer.validate_indexes!(model.prostore_schema)
          end

          # Most boots have nothing to do; find that out without the lock.
          return unless work_pending?(db_conn)

          # Look again with the lock held: another process may have planned or
          # finished the same migration in the meantime.
          migration_id = @conn.adapter.exclusive_transaction(db_conn) { |executor| claim_or_plan(executor) }
          return if migration_id.nil?

          State.mark_migration_running(@conn.adapter, db_conn, migration_id, @runner_id)

          begin
            execute_pending_steps(db_conn, migration_id)
            State.mark_migration_complete(@conn.adapter, db_conn, migration_id, @runner_id)
          rescue ex : Exception
            State.mark_migration_failed(@conn.adapter, db_conn, migration_id, @runner_id, ex.message || ex.class.name)
            raise ex
          ensure
            Lease.release(@conn.adapter, db_conn, migration_id, @runner_id)
          end
        end
      end

      # ---- planning --------------------------------------------------------

      # Public so tests / tooling can compute the same hash the runner uses.
      def compute_source_hash(executor : Adapter::Base::Executor) : String
        compute_source_hash_internal(executor)
      end

      def compute_target_hash : String
        compute_target_hash_internal
      end

      private def compute_source_hash_internal(executor : Adapter::Base::Executor) : String
        source_hash(Drift::SchemaTable.all(@conn.adapter, executor))
      end

      private def source_hash(rows : Array(Drift::SchemaTable::Row)) : String
        io = IO::Memory.new
        io << "prostore-source\n"
        rows.sort_by { |row| {row.table_name, row.kind, row.tag} }.each do |row|
          io << row.table_name << ':' << row.kind << ':' << row.tag << ':' << row.current_name << ':'
          io << canonical_definition(row) << '\n'
        end
        Digest::SHA256.hexdigest(io.to_s)
      end

      # Deterministic per-kind serialization of a row's typed definition.
      # Keys are emitted in a fixed order so the hash is stable across runs.
      # NOTE: this is a content fingerprint, not the on-disk shape — the
      # storage format moved from a single JSON blob (internal v1) to typed
      # columns (v2), but the hash format is determined here.
      private def canonical_definition(row : Drift::SchemaTable::Row) : String
        case row.kind
        when Drift::SchemaTable::KIND_COLUMN
          String.build do |io|
            io << "portable_type=" << row.portable_type
            io << "|nullable=" << bool_canonical(row.nullable)
            io << "|primary=" << bool_canonical(row.primary)
            io << "|auto_increment=" << bool_canonical(row.auto_increment)
            io << "|has_default=" << bool_canonical(row.has_default)
            io << "|default_sql=" << row.default_sql.inspect
            io << "|has_backfill=" << bool_canonical(row.has_backfill)
            io << "|backfill_sql=" << row.backfill_sql.inspect
            io << "|has_lazy=" << bool_canonical(row.has_lazy)
          end
        when Drift::SchemaTable::KIND_INDEX
          String.build do |io|
            io << "columns=" << (row.index_columns || [] of String).join(",")
            io << "|unique=" << bool_canonical(row.index_unique)
            io << "|where_sql=" << row.index_where_sql.inspect
            unless row.to_index.btree?
              io << "|kind=" << row.index_kind << "|language=" << row.index_language
              io << "|path=" << row.index_path.to_json
            end
          end
        when Drift::SchemaTable::KIND_FOREIGN_KEY
          String.build do |io|
            io << "columns=" << (row.fk_columns || [] of String).join(",")
            io << "|references_table=" << row.fk_references_table
            io << "|references_columns=" << (row.fk_references_columns || [] of String).join(",")
            io << "|on_delete=" << row.fk_on_delete
            io << "|on_update=" << row.fk_on_update
          end
        else
          "kind=#{row.kind}"
        end
      end

      private def bool_canonical(value : Bool?) : String
        case value
        when true  then "1"
        when false then "0"
        else            ""
        end
      end

      private def compute_target_hash_internal : String
        io = IO::Memory.new
        io << "prostore-target\n"
        @models.sort_by(&.prostore_table_name).each do |model|
          io << model.prostore_table_name << '|' << model.prostore_fingerprint << '\n'
        end
        Digest::SHA256.hexdigest(io.to_s)
      end

      # Evolve prostore's own bookkeeping schema before anything reads it. Behind
      # the lock, because several processes may boot against an empty database.
      private def prepare_bookkeeping(db_conn : DB::Connection) : Nil
        return if Internal.current?(@conn.adapter, db_conn)
        @conn.adapter.exclusive_transaction(db_conn) do |executor|
          Internal.run(@conn.adapter, executor)
          Bookkeeping.ensure_tables(@conn.adapter, executor)
        end
      end

      private def work_pending?(executor : DB::Connection) : Bool
        return true if find_resumable(executor)
        !pending_operations(executor, Drift::SchemaTable.all(@conn.adapter, executor)).empty?
      end

      # Claim the unfinished migration, or plan a new one. Nil if there is
      # nothing to do. Runs in `exclusive_transaction`, so the migration, its
      # steps and the claim are saved together or not at all.
      private def claim_or_plan(executor : DB::Connection) : Int64?
        if existing = find_resumable(executor)
          if State.steps_for(@conn.adapter, executor, existing.id).empty?
            # An older version crashed before it saved the steps.
            State.mark_migration_aborted(@conn.adapter, executor, existing.id)
          else
            claim(executor, existing.id)
            return existing.id
          end
        end

        schema_rows = Drift::SchemaTable.all(@conn.adapter, executor)
        operations = pending_operations(executor, schema_rows)
        return if operations.empty?

        id = State.insert_migration(@conn.adapter, executor, source_hash(schema_rows), compute_target_hash_internal)
        State.insert_steps(@conn.adapter, executor, id, Steps::Planner.plan(operations))
        claim(executor, id)
        id
      end

      private def claim(executor : DB::Connection, migration_id : Int64) : Nil
        unless Lease.claim(@conn.adapter, executor, migration_id, @runner_id)
          held = current_lease_holder(executor, migration_id)
          raise Prostore::MigrationError.new(
            "Cannot claim migration #{migration_id}: lease held by #{held.inspect}. " \
            "Wait for the other runner, or if it has crashed, the lease will expire " \
            "(default 5m) and become stealable."
          )
        end

        # The claim locked the row, so its status can no longer change.
        unless State.unfinished?(@conn.adapter, executor, migration_id)
          raise Prostore::MigrationError.new(
            "Migration #{migration_id} was just finished or aborted by another process. Run migrate again."
          )
        end
      end

      # The unfinished migration, if any. Raises if it targets another schema:
      # that is an operator error regardless of the local diff result.
      private def find_resumable(executor : DB::Connection) : State::MigrationRow?
        existing = State.find_in_progress(@conn.adapter, executor)
        return if existing.nil?
        target_hash = compute_target_hash_internal
        if existing.target_hash != target_hash
          raise Prostore::FingerprintError.new(
            "An in-progress migration targets schema #{existing.target_hash[0, 12]}…, " \
            "but the application's current schema is #{target_hash[0, 12]}…. " \
            "Either deploy the version that started the migration, abort it via " \
            "`prostore migrate abort #{existing.id}`, or wait for it to complete (ADR-0009)."
          )
        end
        existing
      end

      # Drift fixes come before the model-driven diff.
      private def pending_operations(executor : DB::Connection,
                                     schema_rows : Array(Drift::SchemaTable::Row)) : Array(Diff::Operation::Any)
        Diff::Validator.validate(@models, schema_rows)
        drift_report = Drift::Detector.detect(@conn.adapter, executor, schema_rows)
        changes = Diff::Engine.diff(@models, schema_rows)

        # Do not restore a foreign key that the model removes. It may have been
        # dropped because the rows violate it.
        removed = changes.select(Diff::Operation::DropForeignKey).map { |op| {op.table_name, op.tag} }
        repairs = drift_report.ops.reject do |op|
          op.is_a?(Diff::Operation::AddForeignKey) && removed.includes?({op.table_name, op.foreign_key.tag})
        end
        create_with_new_name(repairs, changes)
        repairs + changes
      end

      # An index that is missing in the database and has a new name in the model
      # cannot be renamed. Create it at the point where its new name is free.
      private def create_with_new_name(repairs : Array(Diff::Operation::Any),
                                       changes : Array(Diff::Operation::Any)) : Nil
        repairs.reject! do |repair|
          next false unless repair.is_a?(Diff::Operation::AddIndex)
          index = repair.index
          rename = ->(op : Diff::Operation::Any) {
            op.is_a?(Diff::Operation::RenameIndex) && op.table_name == repair.table_name && op.tag == index.tag
          }
          position = changes.rindex(&rename)
          next false if position.nil?

          final = changes[position].as(Diff::Operation::RenameIndex)
          changes[position] = Diff::Operation::AddIndex.new(repair.table_name, index.copy_with(name: final.to_name))
          # With swapped names there is a rename to a temporary name as well.
          changes.reject!(&rename)
          true
        end
      end

      # ---- execution -------------------------------------------------------

      private def execute_pending_steps(db_conn : DB::Connection, migration_id : Int64) : Nil
        pk_lookup = build_pk_lookup
        model_lookup = build_model_lookup
        rows = State.steps_for(@conn.adapter, db_conn, migration_id)

        # Background heartbeat fiber renews the lease while a long step is
        # running. If the pool can't spare a second connection (in-memory
        # SQLite), the fiber is a graceful no-op — between-steps heartbeat
        # below still keeps the lease alive. See `HeartbeatFiber`.
        heartbeat = HeartbeatFiber.new(@conn, migration_id, @runner_id)
        heartbeat.start

        begin
          rows.each do |row|
            next if row.status == State::STEP_COMPLETE

            if heartbeat.lost?
              raise Prostore::MigrationError.new(
                "Lease lost (heartbeat reported failure on migration #{migration_id}). " \
                "Another runner stole it; this runner is aborting before the next step."
              )
            end

            step = Steps::Codec.decode(row.kind, row.params)

            State.mark_step_running(@conn.adapter, db_conn, migration_id, row.ordinal)
            begin
              Steps::Executor.execute(@conn.adapter, db_conn, step, pk_lookup, model_lookup) do |executor|
                # Renewing the lease here also undoes the step if another runner
                # took over in the meantime.
                unless Lease.heartbeat(@conn.adapter, executor, migration_id, @runner_id)
                  raise Prostore::MigrationError.new(
                    "Lease lost mid-migration (id=#{migration_id}). Another runner stole it or the " \
                    "migration was aborted; this runner stops."
                  )
                end
                State.mark_step_complete(@conn.adapter, executor, migration_id, row.ordinal)
              end
            rescue ex : Exception
              if current_lease_holder(db_conn, migration_id) == @runner_id
                State.mark_step_failed(@conn.adapter, db_conn, migration_id, row.ordinal)
              end
              raise ex
            end
          end
        ensure
          heartbeat.stop
        end
      end

      private def current_lease_holder(db_conn : DB::Connection, migration_id : Int64) : String?
        db_conn.scalar(
          "SELECT claimed_by FROM #{@conn.adapter.quote_ident(Bookkeeping::MIGRATION_TABLE)} " \
          "WHERE id = #{@conn.adapter.placeholder(1)}",
          migration_id
        ).as(String?)
      end

      private def build_pk_lookup : Hash(String, Array(String))
        h = {} of String => Array(String)
        @models.each do |model|
          if pk = model.prostore_schema.primary_key
            h[model.prostore_table_name] = [pk.name.to_s]
          end
        end
        h
      end

      private def build_model_lookup : Hash(String, Prostore::Model.class)
        @models.to_h { |model| {model.prostore_table_name, model} }
      end
    end
  end
end
