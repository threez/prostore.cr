require "./spec_helper"

# Databases that several connections, threads or processes use at once.

private class ScParent < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :count, Int64, default: 0
end

private class ScChild < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :parent_id, Int64
  foreign_key 1, [:parent_id], references: ScParent
end

private class ScParentNext < Prostore::Model
  table_name "sc_parent"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :count, Int64, default: 0
  field 4, :label, String, backfill: ->(row : ScParentNext) { "#{row.title}!" }
  index 1, [:label]
end

private def sc_models(*models)
  models.to_a.map(&.as(Prostore::Model.class))
end

# Migrate from several threads, each with its own pool, as several processes
# would. Returns the errors.
private def sc_migrate_at_once(backend, models, runners = 6) : Array(Exception)
  results = Channel(Exception?).new(runners)
  # Connected before the start, so that they really run at the same time.
  connections = Array.new(runners) { Prostore::Connection.open(backend.current_url) }
  start = Channel(Nil).new
  threads = connections.map_with_index do |conn, index|
    Fiber::ExecutionContext::Isolated.new("runner-#{index}") do
      start.receive?
      Prostore::Migration::Runner.migrate(conn, models, "runner-#{index}")
      results.send(nil)
    rescue ex
      results.send(ex)
    end
  end
  start.close
  errors = Array.new(runners) { results.receive }.compact
  threads.each(&.wait)
  errors
ensure
  connections.try &.each(&.close)
end

BACKENDS.select(&.shared?).each do |backend|
  describe "#{backend.name}: several connections" do
    it "enforces foreign keys on each of them" do
      backend.with_connection do |conn|
        Prostore.migrate(conn, sc_models(ScParent, ScChild))
        conn.with_connection do |first|
          conn.with_connection do |second|
            conn.with_connection do |third|
              [first, second, third].uniq!.size.should eq(3)
              [first, second, third].each do |db|
                expect_raises(Exception, /foreign key/i) { db.exec("INSERT INTO sc_child (parent_id) VALUES (99)") }
              end
            end
          end
        end
      end
    end

    it "sees a migration on connections that were open before" do
      backend.with_connection do |conn|
        Prostore.migrate(conn, sc_models(ScParent))
        parent = ScParent.new
        parent.name = "a"
        parent.save
        other = Prostore::Connection.open(backend.current_url)
        begin
          other.scalar("SELECT COUNT(*) FROM sc_parent WHERE name = 'a'").should eq(1)
          Prostore.migrate(conn, sc_models(ScParentNext))
          other.scalar("SELECT COUNT(*) FROM sc_parent WHERE title = 'a' AND label = 'a!'").should eq(1)
          Prostore.default_connection = other
          ScParentNext.find(parent.id).label.should eq("a!")
        ensure
          Prostore.default_connection = conn
          other.close
        end
      end
    end

    it "does not lose increments and changes from several threads" do
      backend.with_connection do |conn|
        Prostore.migrate(conn, sc_models(ScParent))
        parent = ScParent.new
        parent.name = "a"
        parent.save

        errors = Channel(Exception?).new(4)
        threads = Array.new(4) do |index|
          Fiber::ExecutionContext::Isolated.new("writer-#{index}") do
            25.times do
              if index == 0
                record = ScParent.find(parent.id)
                record.name += "b"
                record.save
              else
                ScParent.where(id: parent.id).update_all(count: Prostore::SQL.expr("count + 1"))
              end
            end
            errors.send(nil)
          rescue ex
            errors.send(ex)
          end
        end
        Array.new(4) { errors.receive }.compact.should be_empty
        threads.each(&.wait)

        stored = ScParent.find(parent.id)
        {stored.name, stored.count}.should eq({"a" + "b" * 25, 75})
      end
    end

    it "lets transactions that read first wait for each other with immediate" do
      backend.with_connection do |conn|
        Prostore.migrate(conn, sc_models(ScParent))
        ids = Array.new(4) do |index|
          parent = ScParent.new
          parent.name = "p#{index}"
          parent.save.id
        end

        # Separate rows, because PostgreSQL does not lock what is only read.
        errors = Channel(Exception?).new(4)
        threads = ids.map_with_index do |id, index|
          Fiber::ExecutionContext::Isolated.new("transaction-#{index}") do
            25.times do
              conn.transaction(immediate: true) do
                record = ScParent.find(id)
                record.count = record.count.as(Int64) + 1
                record.save
              end
            end
            errors.send(nil)
          rescue ex
            errors.send(ex)
          end
        end
        Array.new(4) { errors.receive }.compact.should be_empty
        threads.each(&.wait)
        ScParent.all.pluck(:count, as: Int64).should eq([25, 25, 25, 25])
      end
    end

    it "migrates once if several runners start at the same time" do
      backend.with_connection do |conn|
        {sc_models(ScParent, ScChild), sc_models(ScParentNext, ScChild)}.each_with_index(1) do |models, count|
          errors = sc_migrate_at_once(backend, models)
          # A runner may find that another one is still working.
          errors.each { |ex| "#{ex.class}: #{ex.message}".should match(/lease held|just finished/) }
          errors.size.should be < 6

          Prostore.migrate(conn, models)
          conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(count)
          conn.scalar("SELECT COUNT(*) FROM prostore_migration WHERE status <> 'complete'").should eq(0)
          conn.exec("INSERT INTO sc_parent (name) VALUES ('a'), ('b')") if count == 1
        end
        ScParentNext.all.order_by(:id).to_a.map(&.label).should eq(["a!", "b!"])
        conn.adapter.introspect_table("sc_parent").indexes.map(&.name).should eq(["sc_parent_label_idx"])
      end
    end
  end
end
