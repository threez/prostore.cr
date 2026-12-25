require "../spec_helper"

# All specs are one program with many models, so this needs one of its own.
describe "a program without models" do
  it "compiles and runs" do
    program = <<-CRYSTAL
      require "./src/prostore"
      require "./src/prostore/web"
      conn = Prostore.setup("sqlite3::memory:?max_pool_size=1")
      conn.exec("CREATE TABLE other (id INTEGER)")
      Prostore.migrate(conn)
      Prostore.delete_all
      Prostore::Web::Handler.new(password: nil)
      print conn.adapter.introspect_table_names.includes?("other")
      begin
        Prostore::Model.prostore_schema
      rescue ex : Prostore::Error
        print " ", ex.message
      end
      CRYSTAL
    output = IO::Memory.new
    status = Process.run("crystal", {"eval"}, input: IO::Memory.new(program), output: output, error: output, chdir: File.expand_path("../..", __DIR__))
    output.to_s.should eq("true Prostore::Model is not a table: inherit from it and declare the fields there")
    status.success?.should be_true
  end
end
