require "../spec_helper"

private def renamed(sql : String, names = {"old" => "new"}) : String
  Prostore::Schema::Condition.rename(sql, names)
end

private def same?(one : String?, other : String?) : Bool
  Prostore::Schema::Condition.same?(one, other)
end

describe Prostore::Schema::Condition do
  it "renames columns in every notation" do
    renamed("old = 0 AND NOT old").should eq(%("new" = 0 AND NOT "new"))
    renamed("OLD>1").should eq(%("new">1))
    renamed(%("old" = `old` + [old])).should eq(%("new" = "new" + [new]))
    renamed("docs.old = 1 AND (old) IS NULL").should eq(%(docs."new" = 1 AND ("new") IS NULL))
    renamed("lower(old) IN (1, old)").should eq(%(lower("new") IN (1, "new")))
    renamed("old::text = 'a'").should eq(%("new"::text = 'a'))
  end

  it "leaves everything else alone" do
    [
      "a = 'old'", "a = 'it''s old'", %q(a = E'\' old'), "a = $$old$$", "a = $x$ $$ old $x$",
      "a = 1 -- old", "a /* old\nold */ = 1", "old(a) = 1", "old (a) = 1", "old.a = 1",
      "a::old = 1", "CAST(a AS old) = 1", "a = 'x' COLLATE old", "a > old '2020-01-01'",
      "older = 1", "x_old = 1", "old_x = 1", "a = 1old", %("older" = 1), "größe_old = 1",
    ].each { |sql| renamed(sql).should eq(sql) }
    renamed("CASE WHEN a THEN 1 END", {"end" => "stop"}).should eq("CASE WHEN a THEN 1 END")
    renamed(%("end" > 1), {"end" => "stop"}).should eq(%("stop" > 1))
  end

  it "renames all columns at once" do
    renamed("a = 1 AND b = 2", {"a" => "b", "b" => "a"}).should eq(%("b" = 1 AND "a" = 2))
    renamed("größe > 1", {"größe" => "order"}).should eq(%("order" > 1))
  end

  it "compares conditions regardless of quotes" do
    same?(%("a" = 'X'), "a = 'X'").should be_true
    same?(nil, nil).should be_true
    same?("a = 'X'", "a = 'x'").should be_false
    same?("a = 1", "b = 1").should be_false
    same?("a = 1", nil).should be_false
  end

  it "recognizes the condition of a live index" do
    equivalent = ->(one : String, other : String) { Prostore::Schema::Condition.equivalent?(one, other) }
    equivalent.call("a > 0 AND b IS NULL", %(((A>0) and "b" is null))).should be_false
    equivalent.call("a > 0 AND b IS NULL", %((("A">0 /* x */ and b is null)))).should be_true
    equivalent.call("(a > 0) OR (b > 0)", "a > 0 OR b > 0").should be_false
    equivalent.call("a = 'X'", "a = 'x'").should be_false
    equivalent.call("a = 'x y'", "a = 'xy'").should be_false
    equivalent.call("a > 1", "a > 10").should be_false

    columns = ["a", "b"]
    Prostore::Schema::Condition.equivalent?("old > 0", "a > 0", columns).should be_true
    Prostore::Schema::Condition.equivalent?("old > 0", "a > 1", columns).should be_false
    Prostore::Schema::Condition.equivalent?("b > 0", "a > 0", columns).should be_false
  end
end
