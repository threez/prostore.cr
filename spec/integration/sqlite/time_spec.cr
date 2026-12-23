require "./spec_helper"

private class TmEvent < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :at, Time
  field 3, :ended, Time?
end

# The result, or the class of the error.
private def attempt(&)
  yield
rescue ex
  ex.class
end

describe "SQLite: reading times" do
  it "reads the same as the driver" do
    texts = [
      "2026-01-02 03:04:05.678", "2026-01-02 03:04:05", "0001-01-01 00:00:00.000",
      "9999-12-31 23:59:59.999", "2024-02-29 00:00:00", "1969-12-31 23:59:59.001",
      # Not in the usual form.
      "2026-01-02 03:04:05.6", "2026-01-02 03:04:05.67", "2026-01-02 03:04:05.678901",
      "2026-1-2 3:4:5", "2026-01-02T03:04:05", "2026-01-02 03:04:05Z", "2026-01-02 03:04:05+02:00",
      "2026-01-02", "", "now", "2026-01-02 03:04", " 2026-01-02 03:04:05",
      # Not valid.
      "2025-02-29 00:00:00", "2026-13-01 00:00:00", "2026-00-10 00:00:00", "2026-01-00 00:00:00",
      "0000-01-01 00:00:00", "2026-01-02 24:00:00", "2026-01-02 03:60:00", "2026-01-02 03:04:60",
      "2026-01-02 03:04:61", "2026-01-0x 03:04:05", "2026-01-02 03:04:05.6x8", "2026/01/02 03:04:05",
      "2026-01-02 03:04:05,678",
    ]
    DB.open("sqlite3::memory:") do |db|
      texts.each do |text|
        expected = attempt { db.query_one("SELECT ?", text, &.read(Time)) }
        {text, attempt { Prostore::Records.parse_sqlite_time(text) }}.should eq({text, expected})
        {text, attempt { db.query_one("SELECT ?", text) { |rs| Prostore::Records.read_time(rs, Time?) } }}
          .should eq({text, expected})
      end
    end
  end

  it "treats NULL like the driver" do
    DB.open("sqlite3::memory:") do |db|
      db.query_one("SELECT NULL") { |rs| Prostore::Records.read_time(rs, Time?) }.should be_nil
      expected = attempt { db.query_one("SELECT NULL", &.read(Time)) }
      expected.should eq(DB::ColumnTypeMismatchError)
      attempt { db.query_one("SELECT NULL") { |rs| Prostore::Records.read_time(rs, Time) } }.should eq(expected)
    end
  end

  it "loads times in UTC with milliseconds" do
    conn = Prostore.setup("sqlite3::memory:?max_pool_size=1", [TmEvent] of Prostore::Model.class)
    begin
      event = TmEvent.new
      event.at = Time.local(2026, 7, 1, 1, 30, 0, nanosecond: 123_000_000, location: Time::Location.fixed(7200))
      event.save
      loaded = TmEvent.find(event.id)
      loaded.at.should eq(Time.utc(2026, 6, 30, 23, 30, 0, nanosecond: 123_000_000))
      loaded.at.utc?.should be_true
      loaded.ended.should be_nil
      TmEvent.all.pluck(:at, as: Time).should eq([loaded.at])
    ensure
      conn.close
    end
  end
end
