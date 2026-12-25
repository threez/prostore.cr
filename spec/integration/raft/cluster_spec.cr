require "./spec_helper"

describe "Prostore::Raft with several nodes" do
  it "writes on every node and reads everywhere" do
    RaftCluster.run do |cluster|
      cluster.nodes[0].conn.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT NOT NULL, n REAL, b BLOB)")
      cluster.nodes.each do |node|
        conn = node.conn
        conn.consistent { conn.scalar("SELECT COUNT(*) FROM notes") }
        result = conn.exec("INSERT INTO notes (body, n, b) VALUES (?, ?, ?)", "from #{node.id}", 1.5, Bytes[0, 255])
        result.rows_affected.should eq(1)
        # The own write is there at once
        conn.scalar("SELECT body FROM notes WHERE id = ?", result.last_insert_id).should eq("from #{node.id}")
      end
      cluster.nodes.each do |node|
        node.conn.consistent { node.conn.scalar("SELECT COUNT(*) FROM notes") }.should eq(3)
      end
      cluster.should_be_equal
    end
  end

  it "lets all nodes write at the same time" do
    RaftCluster.run do |cluster|
      cluster.follower.conn.exec("CREATE TABLE counter (id INTEGER PRIMARY KEY, value INTEGER NOT NULL)")
      cluster.follower.conn.exec("CREATE TABLE entries (id INTEGER PRIMARY KEY AUTOINCREMENT, node TEXT NOT NULL)")
      cluster.leader.conn.exec("INSERT INTO counter VALUES (1, 0)")
      cluster.nodes.each(&.conn.wait_until_ready)

      done = Channel(Exception?).new
      ids = [] of Int64
      cluster.nodes.each do |node|
        2.times do
          spawn do
            10.times do
              node.conn.transaction(immediate: true) do |tx|
                value = tx.connection.scalar("SELECT value FROM counter").as(Int64)
                Fiber.yield
                tx.connection.exec("UPDATE counter SET value = ?", value + 1)
              end
              ids << node.conn.exec("INSERT INTO entries (node) VALUES (?)", node.id).last_insert_id
            end
            done.send(nil)
          rescue ex
            done.send(ex)
          end
        end
      end
      6.times { done.receive.try { |ex| raise ex } }

      ids.uniq.size.should eq(60)
      cluster.should_be_equal
      cluster.follower.conn.scalar("SELECT value FROM counter").should eq(60)
    end
  end
end
