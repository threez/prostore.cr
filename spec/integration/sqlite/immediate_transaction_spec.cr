require "../shared/spec_helper"

# `transaction(immediate: true)` takes the write lock of SQLite at the start.

private class ImItem < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

private def with_two_connections(timeout : Int32, &)
  backend = TestBackend.new("sqlite file", INTEGRATION_SQLITE_FILE_URL.sub("busy_timeout=5000", "busy_timeout=#{timeout}"))
  backend.with_connection do |conn|
    Prostore.migrate(conn, [ImItem] of Prostore::Model.class)
    other = Prostore::Connection.open(backend.current_url)
    begin
      yield conn, other
    ensure
      other.close
    end
  end
end

describe "SQLite: immediate transactions" do
  it "holds the write lock from the start" do
    with_two_connections(timeout: 0) do |conn, other|
      insert = "INSERT INTO im_item (name) VALUES ('other')"
      conn.transaction do
        ImItem.all.count.should eq(0)
        other.exec("SELECT 1")
      end
      conn.transaction(immediate: true) do
        expect_raises(Exception, /locked/) { other.exec(insert) }
        conn.exec("INSERT INTO im_item (name) VALUES ('mine')")
      end
      other.exec(insert)
      ImItem.all.pluck(:name, as: String).should eq(["mine", "other"])
    end
  end

  it "raises without running the block if the lock is taken, and stays usable" do
    with_two_connections(timeout: 0) do |conn, other|
      other.transaction(immediate: true) do
        3.times do
          expect_raises(Exception, /locked/) do
            conn.transaction(immediate: true) { fail "the block must not run" }
          end
        end
        conn.in_transaction?.should be_false
        ImItem.all.count.should eq(0)
      end
      conn.transaction(immediate: true) { conn.exec("INSERT INTO im_item (name) VALUES ('a')") }
      ImItem.all.count.should eq(1)
    end
  end
end
