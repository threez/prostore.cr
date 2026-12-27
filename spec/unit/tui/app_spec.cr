require "../../spec_helper"
require "file_utils"
require "../../../src/prostore/tui/app"

private class AppItem < Prostore::Model
  table_name "app_item"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

private class AppTeam < Prostore::Model
  table_name "app_team"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :code, String
  index 1, [:code], unique: true
end

private class AppPlayer < Prostore::Model
  table_name "app_player"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :team_code, String
  foreign_key 1, [:team_code], references: AppTeam, references_fields: [:code]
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

  def spec_detail : RecordDetail
    @nav.current.as(RecordDetail)
  end

  def spec_open(table : String, key : String) : Nil
    push_detail(table, "id", key)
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

private def with_players(&)
  with_app do |app, conn|
    Prostore::Migration::Runner.migrate(conn, [AppItem, AppTeam, AppPlayer] of Prostore::Model.class)
    conn.exec("INSERT INTO app_team (code) VALUES ('blue'), ('red'), ('indigo')")
    conn.exec("INSERT INTO app_player (team_code) VALUES ('red')")
    yield app, conn
  end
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

  describe "with a foreign key to a column that is not the primary key" do
    it "follows the reference" do
      with_players do |app|
        app.spec_open("app_player", "1")
        app.spec_press(::TUI::Key::Down)
        app.spec_type("f")
        app.spec_detail.row.should eq({"id" => "2", "code" => "red"})
      end
    end

    it "picks the referenced value, with any letter in the search" do
      with_players do |app, conn|
        app.spec_open("app_player", "1")
        app.spec_press(::TUI::Key::Down)
        app.spec_press(::TUI::Key::Tab)
        app.spec_type("/indigo")
        app.spec_press(::TUI::Key::Enter)
        app.spec_press(::TUI::Key::Enter)
        app.spec_detail.row["team_code"].should eq("indigo")
        app.spec_type("s")
        conn.scalar("SELECT team_code FROM app_player").should eq("indigo")
      end
    end
  end
end
