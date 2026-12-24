require "../../spec_helper"
require "../../../src/prostore/tui/browser"
require "../../../src/prostore/tui/widgets/record_detail"

private class RDBinary < Prostore::Model
  table_name "rd_binary"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :data, Bytes
  field 4, :age, Int64
end

private def with_binary_detail(&)
  conn = Prostore::Connection.open("sqlite3::memory:")
  Prostore::Migration::Runner.migrate(conn, [RDBinary] of Prostore::Model.class)
  conn.exec("INSERT INTO rd_binary (name, data, age) VALUES ('a', x'010203', 5)")
  detail = Prostore::TUI::RecordDetail.new(1, 1, 80, 24, Prostore::TUI::Browser.new(conn), "rd_binary", "id", "1")
  yield conn, detail
ensure
  conn.try(&.close)
end

private class RDBool < Prostore::Model
  table_name "rd_bool"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :active, Bool
end

private def press(detail, char : Char)
  detail.handle_key(::TUI::KeyEvent.new(::TUI::Key::Char, char))
end

private def press_down(detail, times : Int32)
  times.times { detail.handle_key(::TUI::KeyEvent.new(::TUI::Key::Down)) }
end

describe "RecordDetail save" do
  it "writes only edited columns, leaving binary data intact" do
    with_binary_detail do |conn, detail|
      detail.set_row_value("name", "b")
      press(detail, 's')
      conn.scalar("SELECT name || quote(data) FROM rd_binary").should eq("bX'010203'")
      detail.dirty.should be_empty
    end
  end

  it "saves a bool so that models can read it" do
    conn = Prostore::Connection.open("sqlite3::memory:")
    Prostore::Migration::Runner.migrate(conn, [RDBool] of Prostore::Model.class)
    conn.exec("INSERT INTO rd_bool (active) VALUES (0)")
    detail = Prostore::TUI::RecordDetail.new(1, 1, 80, 24, Prostore::TUI::Browser.new(conn), "rd_bool", "id", "1")
    detail.set_row_value("active", "true")
    press(detail, 's')
    conn.scalar("SELECT typeof(active) || active FROM rd_bool").should eq("integer1")
  ensure
    conn.try(&.close)
  end

  it "has no single key for a table with several key columns" do
    conn = Prostore::Connection.open("sqlite3::memory:")
    conn.exec("CREATE TABLE pair (a INTEGER, b INTEGER, note TEXT, PRIMARY KEY (a, b))")
    Prostore::TUI::Browser.new(conn).pk_col("pair").should be_nil
  ensure
    conn.try(&.close)
  end

  it "shows binary data as hex and saves edited hex as bytes" do
    with_binary_detail do |conn, detail|
      detail.row["data"].should eq("010203")
      press_down(detail, 2)
      press(detail, 'e')
      " FF".each_char { |char| press(detail, char) }
      detail.handle_key(::TUI::KeyEvent.new(::TUI::Key::Esc))
      press(detail, 's')
      conn.scalar("SELECT typeof(data) || quote(data) FROM rd_binary").should eq("blobX'010203FF'")
      detail.row["data"].should eq("010203ff")
    end
  end

  it "rejects invalid hex and leaves the data unchanged" do
    with_binary_detail do |conn, detail|
      press_down(detail, 2)
      press(detail, 'e')
      press(detail, 'a') # odd number of digits
      detail.handle_key(::TUI::KeyEvent.new(::TUI::Key::Esc))
      detail.field_errors.has_key?("data").should be_true
      press(detail, 's')
      conn.scalar("SELECT quote(data) FROM rd_binary").should eq("X'010203'")
    end
  end

  it "rejects invalid hex set through set_row_value" do
    with_binary_detail do |conn, detail|
      detail.set_row_value("data", "zz")
      press(detail, 's')
      detail.field_errors.has_key?("data").should be_true
      conn.scalar("SELECT quote(data) FROM rd_binary").should eq("X'010203'")
    end
  end

  it "inserts a new record with binary data" do
    with_binary_detail do |conn, _|
      fresh = Prostore::TUI::RecordDetail.for_new_record(1, 1, 80, 24, Prostore::TUI::Browser.new(conn), "rd_binary")
      {"name" => "n", "data" => "beef", "age" => "1"}.each { |col, value| fresh.set_row_value(col, value) }
      press(fresh, 's')
      conn.scalar("SELECT typeof(data) || quote(data) FROM rd_binary WHERE name = 'n'").should eq("blobX'BEEF'")
    end
  end

  it "does not save while a field is invalid" do
    with_binary_detail do |conn, detail|
      detail.set_row_value("name", "b")
      press_down(detail, 3)
      press(detail, 'e')
      press(detail, '-')
      detail.handle_key(::TUI::KeyEvent.new(::TUI::Key::Enter))
      detail.field_errors.has_key?("age").should be_true
      press(detail, 's')
      conn.scalar("SELECT name FROM rd_binary").should eq("a")
    end
  end
end
