require "./spec_helper"

private class RfAuthor < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  index 1, [:name], unique: true
end

private class RfBook < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :author_id, Int64
  field 3, :title, String
  field 4, :added_at, Time?
  field 5, :available, Bool, default: true
  foreign_key 1, [:author_id], references: RfAuthor, on_delete: :cascade
  search_index 1, [:title]
end

private MODELS = [RfAuthor, RfBook] of Prostore::Model.class

private def author(name : String, id : Int64? = nil) : RfAuthor
  RfAuthor.new.tap do |author|
    author.id = id if id
    author.name = name
  end
end

private def book(author_id : Int64, title : String, added_at : Time? = nil) : RfBook
  RfBook.new.tap do |book|
    book.author_id = author_id
    book.title = title
    book.added_at = added_at
  end
end

private def with_books(&)
  RaftCluster.run do |cluster|
    Prostore.migrate(cluster.follower.conn, MODELS)
    cluster.nodes.each(&.conn.wait_until_ready)
    yield cluster, cluster.follower
  end
end

private def raw(cluster, sql : String) : Nil
  cluster.follower.conn.exec(sql)
end

describe "Prostore::Raft writes from a follower" do
  it "replicates what models do" do
    with_books do |cluster, node|
      node.use do |conn|
        ada = author(name: "Ada")
        ada.save
        engine = book(author_id: ada.id, title: "The Analytical Engine", added_at: Time.utc(2026, 1, 2, 3, 4, 5))
        engine.save
        engine.title = "Notes on the Engine"
        engine.available = false
        engine.save
        RfBook.insert_all((1..20).map { |i| book(author_id: ada.id, title: "Volume #{i}") })
        RfAuthor.upsert_all([author(name: "Ada"), author(name: "Bob")], on: :name)
        other = RfAuthor.where(name: "Bob").first!
        book(author_id: other.id, title: "Engine of Bob").save
        RfBook.search("engine").to_a.size.should eq(2)
        # The books go with their author
        other.destroy
        conn.scalar("SELECT COUNT(*) FROM rf_book").should eq(21)
      end
      cluster.should_be_equal
      cluster.leader.use do |conn|
        conn.wait_until_ready
        RfBook.search("engine").to_a.map(&.title).should eq(["Notes on the Engine"])
        RfBook.search("volume").to_a.size.should eq(20)
      end
    end
  end

  it "replicates transactions as a whole" do
    with_books do |cluster, node|
      before = node.conn.version
      node.use do |conn|
        conn.transaction do
          author(name: "one").save
          author(name: "two").save
          # Nobody else sees it before the commit
          cluster.leader.conn.scalar("SELECT COUNT(*) FROM rf_author").should eq(0)
        end
        conn.version.should eq(before + 1)
        expect_raises(Exception, "stop") do
          conn.transaction do
            author(name: "three").save
            raise "stop"
          end
        end
        conn.transaction { RfAuthor.all.to_a }
        conn.transaction { |tx| author(name: "four").save; tx.rollback }
        conn.version.should eq(before + 1)
      end
      cluster.should_be_equal
      cluster.leader.conn.scalar("SELECT COUNT(*) FROM rf_author").should eq(2)
    end
  end

  it "replicates only what is left of savepoints" do
    with_books do |cluster, node|
      node.use do |conn|
        conn.transaction do
          author(name: "kept").save
          conn.transaction do
            conn.exec("UPDATE rf_author SET name = 'changed'")
            author(name: "dropped").save
            raise DB::Rollback.new
          end
          conn.transaction { author(name: "nested").save }
          conn.transaction do
            conn.exec("CREATE TABLE dropped_too (id INTEGER PRIMARY KEY)")
            raise DB::Rollback.new
          end
          author(name: "last").save
        end
      end
      cluster.should_be_equal
      cluster.leader.conn.db.query_one("SELECT group_concat(name) FROM rf_author", as: String).should eq("kept,nested,last")
    end
  end

  it "replicates raw SQL, also through the pool" do
    RaftCluster.run do |cluster|
      conn = cluster.follower.conn
      conn.exec("CREATE TABLE raw (id INTEGER PRIMARY KEY AUTOINCREMENT, a TEXT, r INTEGER)")
      conn.db.exec("INSERT INTO raw (a, r) VALUES (?, random()), (CURRENT_TIMESTAMP, 2)", nil)
      conn.db.query_one("INSERT INTO raw (a) VALUES ('x') RETURNING id", as: Int64).should eq(3)
      conn.transaction do |tx|
        tx.connection.query_all("UPDATE raw SET r = 5 WHERE id > 1 RETURNING id", as: Int64).should eq([2, 3])
      end
      conn.db.exec("WITH big AS (SELECT 100 AS n) INSERT INTO raw (r) SELECT n FROM big")
      conn.db.exec("REPLACE INTO raw (id, a) VALUES (1, 'replaced')")
      # The counter must not go back
      conn.exec("INSERT INTO raw (a) VALUES ('gone')")
      conn.exec("DELETE FROM raw WHERE a = 'gone'")
      conn.transaction { conn.exec("INSERT INTO raw (id) VALUES (50)"); conn.exec("DELETE FROM raw WHERE id = 50") }
      cluster.should_be_equal
      cluster.leader.conn.exec("INSERT INTO raw (a) VALUES ('next')").last_insert_id.should eq(51)
    end
  end

  it "replicates a statement that empties a table, even if it was used before" do
    RaftCluster.run do |cluster|
      conn = cluster.follower.conn
      conn.exec("CREATE TABLE a (id INTEGER PRIMARY KEY, x TEXT)")
      conn.exec("CREATE TABLE b (id INTEGER PRIMARY KEY, x TEXT)")
      3.times do |i|
        conn.exec("INSERT INTO a (x) VALUES ('1'), ('2')")
        conn.exec("INSERT INTO b SELECT * FROM a")
        cluster.should_be_equal
        conn.exec("DELETE FROM a")
        conn.exec("DELETE FROM b")
        cluster.should_be_equal
        cluster.leader.conn.scalar("SELECT COUNT(*) FROM b").should eq(0)
        # SQLite prepares the statements again after a change of the schema
        conn.exec("ALTER TABLE a ADD COLUMN c#{i} TEXT")
        conn.exec("ALTER TABLE b ADD COLUMN c#{i} TEXT")
      end
    end
  end

  it "does not need the others for a write without effect" do
    with_books do |_, node|
      version = node.conn.version
      node.conn.exec("DELETE FROM rf_author WHERE id = 99")
      node.conn.exec("CREATE TABLE IF NOT EXISTS rf_author (id INTEGER)")
      node.conn.exec("CREATE TEMP TABLE mine (id INTEGER)")
      node.conn.exec("INSERT INTO mine VALUES (1)")
      node.conn.version.should eq(version)
    end
  end

  it "keeps the errors of SQLite and goes on afterwards" do
    with_books do |cluster, node|
      node.use do |conn|
        author(name: "a").save
        expect_raises(Exception, "UNIQUE") { author(name: "a").save }
        expect_raises(Exception, "FOREIGN KEY") { book(author_id: 99_i64, title: "x").save }
        expect_raises(Exception, "syntax") { conn.exec("INSERT INTO x y z") }
        conn.exec("CREATE TABLE late (id INTEGER PRIMARY KEY, a INTEGER REFERENCES rf_author (id) DEFERRABLE INITIALLY DEFERRED)")
        3.times do
          expect_raises(Exception, "FOREIGN KEY") { conn.transaction { conn.exec("INSERT INTO late VALUES (1, 99)") } }
        end
        expect_raises(Exception, "FOREIGN KEY") { conn.exec("INSERT INTO late VALUES (1, 99)") }
        author(name: "b").save
      end
      cluster.should_be_equal
      cluster.leader.conn.scalar("SELECT COUNT(*) FROM rf_author").should eq(2)
      cluster.leader.conn.scalar("SELECT COUNT(*) FROM late").should eq(0)
    end
  end

  it "replicates rows that are older than a column with a default" do
    RaftCluster.run do |cluster|
      conn = cluster.follower.conn
      conn.exec("CREATE TABLE a (id INTEGER PRIMARY KEY, x TEXT)")
      conn.exec("INSERT INTO a (x) VALUES ('1'), ('2'), ('3'), ('4'), ('5')")
      conn.exec("ALTER TABLE a ADD COLUMN size INTEGER NOT NULL DEFAULT 7")
      conn.exec("ALTER TABLE a ADD COLUMN note TEXT DEFAULT 'none'")
      conn.exec("UPDATE a SET x = 'one' WHERE id = 1")
      conn.exec("UPDATE a SET size = 8 WHERE id = 2")
      conn.exec("DELETE FROM a WHERE id = 3")
      cluster.should_be_equal

      # Older versions of SQLite would lose this without notice
      set_null = ["UPDATE a SET note = NULL WHERE id = 4", "INSERT OR REPLACE INTO a (id, note) VALUES (5, NULL)"]
      set_null.each do |sql|
        if Prostore::Raft::SQLite.loses_defaults?
          expect_raises(Prostore::Raft::Unsupported, "Use SQLite 3.49") { conn.exec(sql) }
        else
          conn.exec(sql)
        end
      end
      cluster.should_be_equal
      conn.scalar("SELECT COUNT(*) FROM a WHERE note IS NULL").should eq(Prostore::Raft::SQLite.loses_defaults? ? 0 : 2)
    end
  end

  it "stops a node with different data, and says why" do
    RaftCluster.run do |cluster|
      leader = cluster.leader
      leader.conn.exec("CREATE TABLE a (id INTEGER PRIMARY KEY, x TEXT)")
      leader.conn.exec("INSERT INTO a VALUES (1, 'a')")
      cluster.should_be_equal
      other = cluster.follower
      DB.open("sqlite3://#{other.path}", &.exec("UPDATE a SET x = 'changed'"))
      leader.conn.exec("UPDATE a SET x = 'b'")
      RaftCluster.wait("the end of the node") { !other.conn.node.error.nil? }
      expect_raises(Prostore::Raft::Unavailable, "this copy of the database differs") { other.conn.exec("DELETE FROM a") }
    end
  end

  it "refuses what cannot be replicated" do
    RaftCluster.run do |cluster|
      conn = cluster.follower.conn
      conn.exec("CREATE TABLE no_key (x TEXT)")
      conn.exec("CREATE TABLE null_key (x TEXT PRIMARY KEY)")
      conn.exec("CREATE TABLE audited (id INTEGER PRIMARY KEY)")
      conn.exec("CREATE TABLE audit (id INTEGER PRIMARY KEY)")
      conn.exec("INSERT INTO audited DEFAULT VALUES")
      conn.exec("CREATE TRIGGER log_it AFTER INSERT ON audited BEGIN INSERT INTO audit VALUES (NULL); END")

      expect_raises(Prostore::Raft::Unsupported, "no_key") { conn.exec("INSERT INTO no_key VALUES ('a')") }
      expect_raises(Prostore::Raft::Unsupported, "null_key") { conn.exec("INSERT INTO null_key VALUES (NULL)") }
      expect_raises(Prostore::Raft::Unsupported, "log_it") { conn.exec("INSERT INTO audited DEFAULT VALUES") }
      expect_raises(Prostore::Raft::Unsupported) { conn.exec("UPDATE __prostore_raft SET version = 1") }
      expect_raises(Prostore::Raft::Unsupported) { conn.exec("SAVEPOINT a") }
      conn.exec("INSERT INTO audit DEFAULT VALUES")
      cluster.should_be_equal
    end
  end

  it "makes backups that are ordinary databases" do
    with_books do |cluster, node|
      node.use { author(name: "a").save }
      file = File.tempname("backup", ".db")
      begin
        node.conn.adapter.backup(file)
        DB.open("sqlite3://#{file}", &.scalar("SELECT COUNT(*) FROM rf_author")).should eq(1)
      ensure
        File.delete?(file)
      end
      cluster.should_be_equal
    end
  end
end
