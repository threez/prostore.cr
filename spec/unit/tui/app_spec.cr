require "../../spec_helper"
require "file_utils"
require "../../../src/prostore/tui/app"

private class AppItem < Prostore::Model
  table_name "app_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

class Prostore::TUI::App
  def spec_press(key : ::TUI::Key, char : Char = '\0') : Nil
    handle_key(::TUI::KeyEvent.new(key, char))
    # Panes learn while drawing whether they are focused.
    @nav.current.render
  end

  def spec_type(text : String) : Nil
    text.each_char { |char| spec_press(::TUI::Key::Char, char) }
  end

  def spec_grid : RecordGrid
    @record_grid
  end

  def spec_list : TableList
    @table_list
  end

  def spec_sidebar? : Bool
    @split.left_width > 0
  end
end

private def with_app(&)
  conn = Prostore::Connection.open("sqlite3::memory:")
  Prostore::Migration::Runner.migrate(conn, [AppItem] of Prostore::Model.class)
  conn.exec("INSERT INTO app_item (name) VALUES ('quiche'), ('hash')")
  yield Prostore::TUI::App.new(conn), conn
ensure
  conn.try(&.close)
end

describe Prostore::TUI::App do
  it "types the letters of shortcuts into the search of the records" do
    with_app do |app|
      app.spec_grid.load_table("app_item")
      app.spec_press(::TUI::Key::Tab)
      app.spec_type("/h")
      app.spec_sidebar?.should be_true
      app.spec_press(::TUI::Key::Backspace)
      app.spec_type("quich")
      app.spec_grid.title.should contain("/quich")
      app.spec_grid.content_size.should eq(1)
    end
  end

  it "types the letters of shortcuts into the filter of the tables" do
    with_app do |app|
      app.spec_press(::TUI::Key::Up)
      app.spec_type("/h")
      app.spec_sidebar?.should be_true
      app.spec_list.filter_active?.should be_true
      app.spec_press(::TUI::Key::Esc)
      app.spec_type("h")
      app.spec_sidebar?.should be_false
    end
  end

  it "opens a record after the last one was deleted in its details" do
    with_app do |app, conn|
      app.spec_grid.load_table("app_item")
      app.spec_press(::TUI::Key::Tab)
      app.spec_press(::TUI::Key::Down)
      app.spec_press(::TUI::Key::Enter)
      app.spec_type("d")
      conn.scalar("SELECT name FROM app_item").should eq("quiche")
      app.spec_grid.selected_pk.should eq("1")
      app.spec_press(::TUI::Key::Enter)
    end
  end
end
