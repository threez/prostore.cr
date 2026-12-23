require "./spec_helper"
require "../../../src/prostore/tui/browser"

BACKENDS.each do |backend|
  describe "#{backend.name}: TUI paging" do
    it "orders rows by the primary key, also after updates" do
      backend.with_connection do |conn|
        conn.exec("CREATE TABLE tp_pair (a TEXT NOT NULL, b INTEGER NOT NULL, note TEXT, PRIMARY KEY (a, b))")
        conn.exec("INSERT INTO tp_pair VALUES ('y', 2, ''), ('x', 9, ''), ('y', 1, ''), ('x', 1, '')")
        # PostgreSQL moves an updated row to the end.
        conn.exec("UPDATE tp_pair SET note = 'new' WHERE a = 'x' AND b = 1")

        browser = Prostore::TUI::Browser.new(conn)
        pages = (0..3).map { |offset| browser.fetch_rows("tp_pair", 1, offset)[1].first[0, 2] }
        pages.should eq([["x", "1"], ["x", "9"], ["y", "1"], ["y", "2"]])
      end
    end

    it "reads tables without a primary key" do
      backend.with_connection do |conn|
        conn.exec("CREATE TABLE tp_plain (a INTEGER)")
        conn.exec("INSERT INTO tp_plain VALUES (3), (1), (2)")
        browser = Prostore::TUI::Browser.new(conn)
        pages = (0..2).map { |offset| browser.fetch_rows("tp_plain", 1, offset)[1].first.first }
        pages.should eq(["3", "1", "2"])
      end
    end
  end
end
