require "./spec_helper"

# `save` writes only the fields that have changed (ADR-0022).

enum CcState
  Open
  Closed
end

private class CcTask < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :count, Int64, default: 1
  field 4, :note, String?
  field 5, :tags, Array(String), default: -> { [] of String }
  field 6, :data, JSON::Any, default: "{}"
  field 7, :blob, Bytes?
  field 8, :price, BigDecimal?
  field 9, :ratio, Float64?
  field 10, :state, CcState, default: CcState::Open
  field 11, :token, UUID?
  field 12, :due, Time?
  field 13, :done, Bool, default: false

  # Bypasses the setter.
  def rename(title : String)
    @title = title
  end
end

private class CcJson < Prostore::Model
  include JSON::Serializable

  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
end

private def cc_task(title : String = "t") : CcTask
  task = CcTask.new
  task.title = title
  task.save
end

private def with_tasks(backend, &)
  backend.with_connection do |conn|
    Prostore.migrate(conn, [CcTask, CcJson] of Prostore::Model.class)
    yield conn
  end
end

BACKENDS.each do |backend|
  describe "#{backend.name}: saving changed columns" do
    it "keeps changes that others made to other fields" do
      with_tasks(backend) do
        created = cc_task
        first = CcTask.find(created.id)
        second = CcTask.find(created.id)
        first.title = "first"
        first.save
        second.count = 5
        second.save
        # Also for a record that was just created.
        created.note = "note"
        created.save

        task = CcTask.find(created.id)
        {task.title, task.count, task.note}.should eq({"first", 5, "note"})
      end
    end

    it "writes nothing if nothing has changed" do
      with_tasks(backend) do |conn|
        task = CcTask.find(cc_task.id)
        conn.exec("UPDATE cc_task SET title = 'other'")
        task.title = "t"
        task.save
        CcTask.find(task.id).title.should eq("other")
      end
    end

    it "notices a change of every type" do
      with_tasks(backend) do
        id = cc_task.id
        changes = [
          ->(task : CcTask) { task.title = "x"; nil },
          ->(task : CcTask) { task.count = 3; nil },
          # Has the same Object#hash as 3.
          ->(task : CcTask) { task.count = Int64::MAX; nil },
          ->(task : CcTask) { task.note = ""; nil },
          ->(task : CcTask) { task.note = nil; nil },
          ->(task : CcTask) { task.tags << "a"; nil },
          ->(task : CcTask) { task.data.as_h["k"] = JSON::Any.new(3_i64); nil },
          ->(task : CcTask) { task.data.as_h["k"] = JSON::Any.new(Int64::MAX); nil },
          ->(task : CcTask) { task.blob = Bytes[1, 2]; nil },
          ->(task : CcTask) { task.blob.not_nil![0] = 9_u8; nil },
          ->(task : CcTask) { task.price = BigDecimal.new("1.5"); nil },
          ->(task : CcTask) { task.ratio = 0.5; nil },
          ->(task : CcTask) { task.ratio = 0.0; nil },
          ->(task : CcTask) { task.state = CcState::Closed; nil },
          ->(task : CcTask) { task.token = UUID.new("5b5a9b5e-7e0c-4b0e-9c58-0f1c6d1f2a3b"); nil },
          ->(task : CcTask) { task.due = Time.utc(2026, 1, 2); nil },
          ->(task : CcTask) { task.done = true; nil },
          ->(task : CcTask) { task.rename("y"); nil },
          ->(task : CcTask) { task.ratio = nil; task.due = nil; nil },
          ->(task : CcTask) { task.token = nil; task.price = nil; task.blob = nil; nil },
        ]
        values = ->(task : CcTask) {
          {task.title, task.count, task.note, task.tags, task.data, task.blob, task.price,
           task.ratio, task.state, task.token, task.due, task.done}
        }
        # Changes to a freshly loaded record and to one that is kept.
        kept = CcTask.find(id)
        changes.each do |change|
          change.call(kept)
          kept.save
          values.call(CcTask.find(id)).should eq(values.call(kept))
        end
        changes.each do |change|
          task = CcTask.find(id)
          change.call(task)
          task.save
          values.call(CcTask.find(id)).should eq(values.call(task))
        end
      end
    end

    it "does not take differently formatted JSON for a change" do
      with_tasks(backend) do |conn|
        id = cc_task.id
        conn.exec(%(UPDATE cc_task SET data = '{ "b" : [1,  2] }', tags = '[ "x" ]'))
        task = CcTask.find(id)
        conn.exec(%(UPDATE cc_task SET data = '{"other": 1}', tags = '["other"]'))
        task.title = "new"
        task.save
        stored = CcTask.find(id)
        {stored.title, stored.tags, stored.data["other"].as_i}.should eq({"new", ["other"], 1})

        task.data.as_h["b"] = JSON::Any.new("changed")
        task.save
        CcTask.find(id).data["b"].should eq("changed")
      end
    end

    it "keeps the bookkeeping out of JSON::Serializable" do
      with_tasks(backend) do
        record = CcJson.from_json(%({"title": "from json"})).save
        json = CcJson.find(record.id).to_json
        json.should contain(%("title":"from json"))
        json.should_not contain("prostore_stored")
      end
    end

    it "raises if the changed record was deleted" do
      with_tasks(backend) do |conn|
        task = cc_task
        conn.exec("DELETE FROM cc_task")
        task.title = "x"
        2.times { expect_raises(Prostore::Error, /no row with primary key/) { task.save } }
      end
    end

    it "writes nil to a field that was not selected" do
      with_tasks(backend) do
        task = cc_task
        task.note = "note"
        task.save
        partial = CcTask.all.select(:id, :title).first!
        partial.note = nil
        partial.save
        CcTask.find(task.id).note.should be_nil
      end
    end

    it "writes a change again after a rollback" do
      with_tasks(backend) do |conn|
        task = cc_task
        task.title = "new"
        conn.transaction do
          task.save
          raise DB::Rollback.new
        end
        CcTask.find(task.id).title.should eq("t")
        task.save
        CcTask.find(task.id).title.should eq("new")

        task.title = "newer"
        conn.transaction do |tx|
          task.save
          tx.rollback
        end
        task.save
        CcTask.find(task.id).title.should eq("newer")
      end
    end

    it "writes a change again after a rolled back savepoint" do
      with_tasks(backend) do |conn|
        task = cc_task
        conn.transaction do
          task.title = "outer"
          task.save
          conn.transaction do
            task.title = "inner"
            task.save
            raise DB::Rollback.new
          end
        end
        CcTask.find(task.id).title.should eq("outer")
        task.save
        CcTask.find(task.id).title.should eq("inner")
      end
    end

    it "keeps changes of others after a committed transaction" do
      with_tasks(backend) do |conn|
        created = nil
        conn.transaction do
          conn.transaction { created = cc_task }
          created.not_nil!.count = 2
          created.not_nil!.save
        end
        task = created.not_nil!
        conn.exec("UPDATE cc_task SET title = 'other', count = 9")
        task.note = "note"
        task.save
        stored = CcTask.find(task.id)
        {stored.title, stored.count, stored.note}.should eq({"other", 9, "note"})
      end
    end

    it "also tracks records from insert_all" do
      with_tasks(backend) do |conn|
        task = CcTask.new
        task.title = "bulk"
        CcTask.insert_all([task])
        conn.exec("UPDATE cc_task SET title = 'other'")
        task.note = "note"
        task.save
        CcTask.find(task.id).title.should eq("other")
      end
    end
  end
end
