require "./spec_helper"

private class SafeNote < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :body, String?
end

private class OrderBase < Prostore::Model
  table_name "order_base"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :low, Int64
  field 3, :high, Int64
end

# Fields out of tag order, plus a field renamed in the same migration.
private class OrderBackfilled < Prostore::Model
  table_name "order_base"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 3, :top, Int64
  field 2, :low, Int64
  field 4, :label, String, backfill: ->(row : OrderBackfilled) { "#{row.low}-#{row.top}" }
end

BACKENDS.each do |backend|
  describe "#{backend.name}: saving a partially selected record" do
    it "keeps columns that were not selected and writes assigned ones" do
      backend.with_connection do |conn|
        Prostore::Migration::Runner.migrate(conn, [SafeNote] of Prostore::Model.class)
        note = SafeNote.new
        note.title = "old"
        note.body = "keep"
        note.save

        partial = SafeNote.all.select(:id, :title).first!
        partial.title = "new"
        partial.save
        SafeNote.find(note.id).title.should eq("new")
        SafeNote.find(note.id).body.should eq("keep")

        partial.body = "assigned"
        partial.save
        SafeNote.find(note.id).body.should eq("assigned")
      end
    end

    it "raises when the primary key was not selected" do
      backend.with_connection do |conn|
        Prostore::Migration::Runner.migrate(conn, [SafeNote] of Prostore::Model.class)
        note = SafeNote.new
        note.title = "old"
        note.save

        partial = SafeNote.all.select(:title).first!
        expect_raises(Prostore::Error, /primary key was not loaded/) { partial.save }
      end
    end
  end

  describe "#{backend.name}: lambda backfill" do
    it "maps columns by name, also for fields renamed in the same migration" do
      backend.with_connection do |conn|
        Prostore::Migration::Runner.migrate(conn, [OrderBase] of Prostore::Model.class)
        row = OrderBase.new
        row.low = 1
        row.high = 2
        row.save
        Prostore::Migration::Runner.migrate(conn, [OrderBackfilled] of Prostore::Model.class)
        OrderBackfilled.all.first!.label.should eq("1-2")
      end
    end
  end

  describe "#{backend.name}: field names in queries" do
    it "quotes names so they cannot inject SQL" do
      backend.with_connection do |conn|
        Prostore::Migration::Runner.migrate(conn, [SafeNote] of Prostore::Model.class)
        expect_raises(Exception) do
          SafeNote.all.order_by(%(id" = (SELECT 1) --)).to_a
        end
        rendered = Prostore::Query::Renderer.render_select(
          "t", ["id"],
          Prostore::Query::Renderer::Plan.new(
            predicates: [Prostore::Q.eq(%(a" OR 1=1 --), 1)] of Prostore::Query::AST::Predicate),
          conn.adapter)
        rendered.sql.should contain(%("a"" OR 1=1 --" = ))
      end
    end
  end
end
