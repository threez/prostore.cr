require "./spec_helper"

# Model calls take part in the transaction of their fiber (ADR-0020).

private class TxAccount < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :balance, Int64, default: 0
  index 1, [:name], unique: true
end

private def tx_account(name : String) : TxAccount
  account = TxAccount.new
  account.name = name
  account.save
end

private def tx_names : Array(String)
  TxAccount.all.order_by(:id).to_a.map(&.name)
end

private def with_accounts(backend, &)
  backend.with_connection do |conn|
    Prostore.migrate(conn, [TxAccount] of Prostore::Model.class)
    yield conn
  end
end

BACKENDS.each do |backend|
  describe "#{backend.name}: transactions" do
    it "commits model writes and returns the value of the block" do
      with_accounts(backend) do |conn|
        conn.transaction { tx_account("a").name }.should eq("a")
        conn.in_transaction?.should be_false
        tx_names.should eq(["a"])
      end
    end

    it "stays usable after a commit that fails" do
      with_accounts(backend) do |conn|
        conn.exec("CREATE TABLE tx_late (id INTEGER PRIMARY KEY, account BIGINT REFERENCES tx_account (id) DEFERRABLE INITIALLY DEFERRED)")
        committed = false
        {false, true, false}.each do |immediate|
          expect_raises(Exception, /foreign key/i) do
            conn.transaction(immediate: immediate) do
              conn.on_commit { committed = true }
              tx_account("lost")
              # Is only checked by COMMIT
              conn.exec("INSERT INTO tx_late VALUES (1, 99)")
            end
          end
        end
        conn.in_transaction?.should be_false
        committed.should be_false

        # Would be lost with a transaction that is still open
        tx_account("a")
        conn.transaction { tx_account("b") }
        expect_raises(Exception, "boom") { conn.transaction { tx_account("c"); raise "boom" } }
        tx_names.should eq(["a", "b"])
        conn.scalar("SELECT COUNT(*) FROM tx_late").should eq(0)
      end
    end

    it "undoes save, update, destroy and raw SQL when the block raises" do
      with_accounts(backend) do |conn|
        kept = tx_account("kept")
        changed = tx_account("changed")
        expect_raises(Exception, "boom") do
          conn.transaction do
            tx_account("new")
            kept.destroy
            changed.name = "other"
            changed.save
            conn.exec("INSERT INTO tx_account (name) VALUES ('raw')")
            # Its own writes are visible inside.
            tx_names.should eq(["other", "new", "raw"])
            TxAccount.all.count.should eq(3)
            TxAccount.where(name: "kept").exists?.should be_false
            conn.scalar("SELECT COUNT(*) FROM tx_account").should eq(3)
            raise "boom"
          end
        end
        conn.in_transaction?.should be_false
        tx_names.should eq(["kept", "changed"])
      end
    end

    it "rolls back silently with DB::Rollback" do
      with_accounts(backend) do |conn|
        conn.transaction do
          tx_account("a")
          raise DB::Rollback.new
        end
        tx_names.should be_empty
      end
    end

    it "makes nested transactions savepoints" do
      with_accounts(backend) do |conn|
        conn.transaction do
          tx_account("outer")
          conn.transaction { tx_account("inner") }
          conn.transaction do
            tx_account("undone")
            raise DB::Rollback.new
          end
          tx_account("after")
        end
        tx_names.should eq(["outer", "inner", "after"])

        conn.transaction do
          conn.transaction { tx_account("released") }
          raise DB::Rollback.new
        end
        tx_names.should eq(["outer", "inner", "after"])
      end
    end

    it "continues after a failed statement in a nested transaction" do
      with_accounts(backend) do |conn|
        conn.transaction do
          tx_account("a")
          expect_raises(Exception) { conn.transaction { tx_account("a") } }
          tx_account("b")
        end
        tx_names.should eq(["a", "b"])
      end
    end

    it "commits, rolls back and nests with immediate" do
      with_accounts(backend) do |conn|
        conn.transaction(immediate: true) do
          tx_account("a")
          conn.transaction(immediate: true) { tx_account("inner") }
          conn.transaction { tx_account("plain") }
        end.should_not be_nil
        expect_raises(Exception, "boom") do
          conn.transaction(immediate: true) do
            tx_account("undone")
            raise "boom"
          end
        end
        tx_names.should eq(["a", "inner", "plain"])

        # The lock belongs to the outermost transaction.
        conn.transaction do
          expect_raises(Prostore::Error, /cannot be immediate/) { conn.transaction(immediate: true) { } }
          tx_account("still open")
        end
        conn.transaction(immediate: true) do |tx|
          tx.commit
          conn.transaction { tx_account("later") }
        end
        tx_names.last(2).should eq(["still open", "later"])
      end
    end

    it "handles tx.rollback and tx.commit inside the block" do
      with_accounts(backend) do |conn|
        conn.transaction do |tx|
          tx_account("undone")
          tx.rollback
          tx_account("outside")
          conn.transaction do
            tx_account("second")
            raise DB::Rollback.new
          end
        end
        tx_names.should eq(["outside"])
      end
    end

    it "runs a query built before the transaction inside it" do
      with_accounts(backend) do |conn|
        query = TxAccount.where(name: "a")
        conn.transaction do
          tx_account("a")
          query.count.should eq(1)
          raise DB::Rollback.new
        end
        query.count.should eq(0)
      end
    end

    it "allows writes while iterating" do
      with_accounts(backend) do |conn|
        3.times { |i| tx_account("n#{i}") }
        conn.transaction do
          TxAccount.all.each do |account|
            account.balance += 5
            account.save
            TxAccount.all.to_a.size.should eq(3)
          end
        end
        TxAccount.where(balance: 5_i64).count.should eq(3)
      end
    end

    it "includes delete_all and refuses to migrate" do
      with_accounts(backend) do |conn|
        tx_account("a")
        conn.transaction do
          Prostore.delete_all([TxAccount] of Prostore::Model.class, conn)
          TxAccount.all.count.should eq(0)
          raise DB::Rollback.new
        end
        TxAccount.all.count.should eq(1)

        expect_raises(Prostore::Error, /inside a transaction/) do
          conn.transaction { Prostore.migrate(conn, [TxAccount] of Prostore::Model.class) }
        end
      end
    end
  end
end

# In-memory SQLite has only one connection.
describe "transactions and fibers" do
  BACKENDS.reject(&.name.==("sqlite")).each do |backend|
    it "keeps other fibers out of the transaction on #{backend.name}" do
      backend.with_connection do |conn|
        Prostore.migrate(conn, [TxAccount] of Prostore::Model.class)
        seen = Channel(Int64 | Exception).new

        conn.transaction do
          tx_account("a")
          spawn do
            seen.send(TxAccount.all.count)
          rescue ex
            seen.send(ex)
          end
          seen.receive.should eq(0)
          TxAccount.all.count.should eq(1)
        end

        spawn do
          seen.send(TxAccount.all.count)
        rescue ex
          seen.send(ex)
        end
        seen.receive.should eq(1)
      end
    end
  end
end
