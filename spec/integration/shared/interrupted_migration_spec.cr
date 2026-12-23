require "./spec_helper"

# Migrations that stop somewhere and are resumed.

enum ImKind
  A
  B
end

enum ImKindWide
  A
  B
  C
end

private class ImBase < Prostore::Model
  table_name "im"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :kind, ImKind
end

private class ImNext < Prostore::Model
  table_name "im"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :sort, ImKindWide
  field 3, :label, String, default: "d", backfill: SQL.expr("'filled'")
  field 4, :kind, String?
  field 5, :code, String, backfill: ->(row : ImNext) { ImNext.code(row) }
  index 1, [:label]

  class_property fail_after : Int32? = nil

  def self.code(row) : String
    if left = fail_after
      raise "stopped" if left == 0
      self.fail_after = left - 1
    end
    "#{row.sort}-#{row.id}"
  end
end

private IM_TABLES = {"prostore_migration", "prostore_migration_step", "prostore_schema"}

private def im_migrate(conn, model)
  Prostore::Migration::Runner.migrate(conn, [model] of Prostore::Model.class)
end

# Make the n-th write to the bookkeeping tables fail, and all that follow. This
# has the same effect as a crash there: what was not committed is gone.
# The message contains "constraint" because SQLite reports the error once more
# when the connection is closed, and `with_connection` ignores those.
private def im_with_crash(backend, conn, stop_at, &)
  if backend.name == "postgres"
    # A sequence keeps counting when the transaction is rolled back.
    conn.exec("CREATE SEQUENCE im_writes")
    conn.exec("CREATE FUNCTION im_crash() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " \
              "IF nextval('im_writes') >= #{stop_at} THEN RAISE EXCEPTION 'constraint crash'; END IF; " \
              "IF TG_OP = 'DELETE' THEN RETURN OLD; END IF; RETURN NEW; END $$")
    IM_TABLES.each do |table|
      conn.exec("CREATE TRIGGER im_crash BEFORE INSERT OR UPDATE OR DELETE ON #{table} " \
                "FOR EACH ROW EXECUTE FUNCTION im_crash()")
    end
    begin
      yield
    ensure
      IM_TABLES.each { |table| conn.exec("DROP TRIGGER im_crash ON #{table}") }
      conn.exec("DROP FUNCTION im_crash")
      conn.exec("DROP SEQUENCE im_writes")
    end
  else
    conn.exec("CREATE TABLE im_writes (n INTEGER)")
    conn.exec("INSERT INTO im_writes VALUES (0)")
    events = IM_TABLES.to_a.cartesian_product(["INSERT", "UPDATE", "DELETE"])
    events.each do |(table, event)|
      conn.exec("CREATE TRIGGER im_crash_#{table}_#{event} BEFORE #{event} ON #{table} BEGIN " \
                "UPDATE im_writes SET n = n + 1; " \
                "SELECT RAISE(ABORT, 'constraint crash') WHERE (SELECT n FROM im_writes) >= #{stop_at}; END")
    end
    begin
      yield
    ensure
      events.each { |(table, event)| conn.exec("DROP TRIGGER im_crash_#{table}_#{event}") }
      conn.exec("DROP TABLE im_writes")
    end
  end
end

# Continue like a new process: with a new connection, if possible, and only
# after the lease of the stopped one has expired.
private def im_resume(backend, conn)
  conn.exec("UPDATE prostore_migration SET claimed_until = '2000-01-01T00:00:00Z' WHERE claimed_by IS NOT NULL")
  return im_migrate(conn, ImNext) unless backend.shared?
  other = Prostore::Connection.open(backend.current_url)
  begin
    im_migrate(other, ImNext)
  ensure
    other.close
  end
end

private def im_check(conn, rows)
  conn.scalar("SELECT COUNT(*) FROM im WHERE label = 'filled' AND sort = 'A' AND kind IS NULL").should eq(rows)
  ImNext.all.to_a.count { |row| row.code == "A-#{row.id}" }.should eq(rows)
  table = conn.adapter.introspect_table("im")
  table.columns.map { |column| {column.name, column.nullable} }.sort_by!(&.first)
    .should eq([{"code", false}, {"id", false}, {"kind", true}, {"label", false}, {"sort", false}])
  table.indexes.map(&.name).should eq(["im_label_idx"])
  conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(2)
  conn.scalar("SELECT COUNT(*) FROM prostore_migration WHERE status <> 'complete'").should eq(0)
  # The wider CHECK is there.
  conn.exec("INSERT INTO im (sort, code) VALUES ('C', 'c')")
  expect_raises(Exception) { conn.exec("INSERT INTO im (sort, code) VALUES ('X', 'x')") }
end

BACKENDS.each do |backend|
  describe "#{backend.name}: interrupted migrations" do
    it "resumes after a stop at any bookkeeping write" do
      stops = 0
      # Creating files is slow on some systems, and "sqlite" tests every write.
      step = backend.name == "sqlite file" ? 6 : 1
      (1..200).step(step) do |stop_at|
        finished = false
        backend.with_connection do |conn|
          im_migrate(conn, ImBase)
          conn.exec("INSERT INTO im (kind) VALUES ('A')")
          im_with_crash(backend, conn, stop_at) do
            im_migrate(conn, ImNext)
            finished = true
          rescue ex
            ex.message.to_s.should contain("constraint crash")
            stops += 1
          end
          im_resume(backend, conn)
          im_check(conn, 1)
        end
        break if finished
      end
      stops.should be > 15 // step
      stops.should be < 200 // step
    end

    it "resumes a backfill that stopped between two rows" do
      {0, 1, 1500}.each do |fail_after|
        backend.with_connection do |conn|
          im_migrate(conn, ImBase)
          ImBase.insert_all(Array.new(2100) { ImBase.new.tap(&.kind = ImKind::A) })
          ImNext.fail_after = fail_after
          expect_raises(Exception, "stopped") { im_migrate(conn, ImNext) }
          ImNext.fail_after = nil
          im_resume(backend, conn)
          im_check(conn, 2100)
        end
      end
    ensure
      ImNext.fail_after = nil
    end
  end
end
