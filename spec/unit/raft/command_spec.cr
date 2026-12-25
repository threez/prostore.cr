require "../../spec_helper"
require "../../../src/prostore/raft"

private alias Command = Prostore::Raft::Command

describe Prostore::Raft::Command do
  it "survives the way through the log" do
    args = [nil, Int64::MIN, 1.5, "ä\0", Bytes[0, 255]] of Command::Value
    segments = [Bytes[1, 2, 3], Command::Statement.new("CREATE TABLE t (id)", args), Bytes.empty] of Command::Segment
    command = Command.from_slice(Command.new(UInt64::MAX, 2_u64, 3_u64, segments, [{"t", 5_i64}], true, "abc").to_slice)

    {command.id, command.lineage, command.base, command.origin}.should eq({UInt64::MAX, 2_u64, 3_u64, "abc"})
    command.segments.should eq(segments)
    command.sequences.should eq([{"t", 5_i64}])
    command.foreign_keys?.should be_true

    plain = Command.from_slice(Command.new(1_u64, 2_u64, 3_u64, [] of Command::Segment).to_slice)
    plain.sequences.should be_nil
    plain.foreign_keys?.should be_false
  end

  it "refuses the format of a newer version" do
    data = Command.new(1_u64, 2_u64, 3_u64, [] of Command::Segment).to_slice
    data[0] = 9_u8
    expect_raises(Prostore::Raft::Error, "update all nodes") { Command.from_slice(data) }
  end
end

describe Prostore::Raft::WriteLock do
  it "is passed on in the order of asking" do
    lock = Prostore::Raft::WriteLock.new(10.seconds)
    lock.acquire(1_u64, 0.seconds).should be_true
    lock.acquire(1_u64, 0.seconds).should be_true
    order = [] of UInt64
    done = Channel(Nil).new
    {2_u64, 3_u64, 4_u64}.each do |token|
      # Keeps its place although it asks several times
      lock.acquire(token, 1.millisecond).should be_false
      spawn do
        if lock.acquire(token, 5.seconds)
          order << token
          lock.release(token)
        end
        done.send(nil)
      end
    end
    Fiber.yield
    lock.release(3_u64) # gives up, although it is still waiting
    done.receive
    order.should be_empty
    lock.release(1_u64)
    2.times { done.receive }
    order.should eq([2, 4])
  end

  it "forgets owners that are not heard of" do
    lock = Prostore::Raft::WriteLock.new(60.milliseconds)
    lock.acquire(1_u64, 0.seconds).should be_true
    lock.acquire(2_u64, 10.milliseconds).should be_false
    sleep 30.milliseconds
    lock.renew(1_u64).should be_true
    lock.renew(2_u64).should be_false
    sleep 40.milliseconds
    lock.acquire(2_u64, 0.seconds).should be_false
    lock.acquire(2_u64, 500.milliseconds).should be_true
    lock.renew(1_u64).should be_false
  end
end

describe Prostore::Raft::ReplicatedStatement::Kind do
  it "recognises statements, whatever is in front of them" do
    kind = ->(sql : String) { Prostore::Raft::ReplicatedStatement::Kind.of(sql).to_s }
    {
      "BEGIN" => "Begin", "begin deferred" => "Begin", " BEGIN  IMMEDIATE" => "BeginImmediate", "BEGIN\nEXCLUSIVE" => "BeginImmediate",
      "COMMIT" => "Commit", "END TRANSACTION" => "Commit", "ROLLBACK" => "Rollback", "ROLLBACK TO x" => "RollbackTo",
      "rollback transaction to savepoint x" => "RollbackTo", "SAVEPOINT x" => "Savepoint", "RELEASE x" => "Release",
      "-- a\n/* b */ CREATE TABLE x (y)" => "Schema", "CREATE TEMP TABLE x (y)" => "Local", "PRAGMA foreign_keys = ON" => "Local",
      "PRAGMA user_version" => "Local", "PRAGMA user_version = 3" => "Maintenance", "ANALYZE" => "Maintenance",
      "VACUUM INTO 'x'" => "Local", "INSERT INTO x VALUES (1)" => "Other", "SELECT 1" => "Other", "" => "Other",
    }.each { |sql, expected| kind.call(sql).should eq(expected) }
  end
end
