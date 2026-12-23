require "../spec_helper"

private alias Identifier = Prostore::Schema::Identifier

describe Prostore::Schema::Identifier do
  it "keeps names of up to 63 bytes" do
    Identifier.shorten("user_email_idx").should eq("user_email_idx")
    Identifier.shorten("a" * 63).should eq("a" * 63)
    Identifier.shorten("a" * 54, "_enum_chk").should eq("a" * 54 + "_enum_chk")
  end

  it "shortens longer names to 63 bytes with a stable hash" do
    name = Identifier.shorten("a" * 64)
    name.should eq("a" * 54 + "_ffe054fe")
    name.bytesize.should eq(63)
    Identifier.shorten("a" * 63 + "b").should_not eq(name)
  end

  it "keeps the suffix" do
    name = Identifier.shorten("a" * 70, "_enum_chk")
    name.bytesize.should eq(63)
    name.should end_with("_enum_chk")
  end

  it "does not split characters" do
    name = Identifier.shorten("a" + "ü" * 40)
    name.valid_encoding?.should be_true
    name.bytesize.should be <= 63
  end

  it "recognizes names that PostgreSQL has cut" do
    long = "b" * 70
    Identifier.same?(long, "b" * 63).should be_true
    Identifier.same?(long, "b" * 62).should be_false
    Identifier.same?("b" * 63, "b" * 62).should be_false
    Identifier.same?("short", "short").should be_true
    # ü would end at byte 64.
    Identifier.same?("c" * 62 + "üü", "c" * 62).should be_true
  end
end
