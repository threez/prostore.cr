require "./spec_helper"

private class DtPrice < Prostore::Model
  table_name "dt_price"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :whole, BigDecimal, default: 10
  field 3, :text, BigDecimal, default: "1.50"
  field 4, :exact, BigDecimal, default: 9.99
  field 5, :expr, BigDecimal, default: SQL.expr("20")
  field 6, :large, BigDecimal, default: "12345678901234567890.120"
end

private class DtBefore < Prostore::Model
  table_name "dt_add"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :count, Int64
end

private class DtAfter < Prostore::Model
  table_name "dt_add"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :count, Int64
  field 3, :same, BigDecimal, default: 5, backfill: 5
  field 4, :other, BigDecimal, default: 5, backfill: 7
  field 5, :computed, BigDecimal, default: 0, backfill: SQL.expr("count * 2")
  field 6, :expression, BigDecimal, default: SQL.expr("(1 + 2)")
end

private class DtUnique < Prostore::Model
  table_name "dt_unique"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :price, BigDecimal, default: 10
  index 1, [:price], unique: true
end

private def dt_migrate(conn, model)
  Prostore::Migration::Runner.migrate(conn, [model] of Prostore::Model.class)
end

# As if an older version had created the column with `default: 10`.
private def dt_old_default(conn, table : String, column : String)
  conn.exec("UPDATE prostore_schema SET default_sql = '10' WHERE table_name = '#{table}' AND current_name = '#{column}'")
end

private def dt_texts(conn, table : String, column : String) : Array(String)
  texts = [] of String
  conn.query_each("SELECT CAST(#{column} AS TEXT) FROM #{table} ORDER BY id") { |rs| texts << rs.read(String) }
  texts
end

BACKENDS.each do |backend|
  describe "#{backend.name}: decimals written by the database" do
    it "finds defaults like values written by save" do
      backend.with_connection do |conn|
        dt_migrate(conn, DtPrice)
        conn.exec("INSERT INTO dt_price DEFAULT VALUES")
        saved = DtPrice.new
        saved.expr = BigDecimal.new(20)
        saved.save

        DtPrice.where(whole: BigDecimal.new(10)).count.should eq(2)
        DtPrice.where(text: BigDecimal.new("1.5")).count.should eq(2)
        DtPrice.where(exact: BigDecimal.new("9.99")).count.should eq(2)
        DtPrice.where(expr: BigDecimal.new(20)).count.should eq(2)
        DtPrice.where(large: BigDecimal.new("12345678901234567890.12")).count.should eq(2)
      end
    end

    it "finds the values of a new column in existing rows" do
      backend.with_connection do |conn|
        dt_migrate(conn, DtBefore)
        2.times { |i| conn.exec("INSERT INTO dt_add (count) VALUES (#{i + 3})") }
        dt_migrate(conn, DtAfter)

        DtAfter.where(same: BigDecimal.new(5)).count.should eq(2)
        DtAfter.where(other: BigDecimal.new(7)).count.should eq(2)
        DtAfter.where(computed: BigDecimal.new(8)).count.should eq(1)
        DtAfter.where(expression: BigDecimal.new(3)).count.should eq(2)
      end
    end

    it "takes numbers and strings for a decimal field" do
      backend.with_connection do |conn|
        dt_migrate(conn, DtPrice)
        conn.exec("INSERT INTO dt_price DEFAULT VALUES")
        DtPrice.where(whole: 10).count.should eq(1)
        DtPrice.where(whole: 10.0).count.should eq(1)
        DtPrice.where(whole: [10, 11]).count.should eq(1)
        DtPrice.where(Prostore::Q.ne(:whole, 10)).count.should eq(0)
        DtPrice.where(whole: 10).update_all(whole: 3)
        DtPrice.where(whole: BigDecimal.new(3)).count.should eq(1)
      end
    end

    it "keeps the fingerprint and plans nothing for an unchanged model" do
      backend.with_connection do |conn|
        2.times { dt_migrate(conn, DtPrice) }
        conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(1)
      end
    end

    it "converts the rows of an older version in the next migration" do
      backend.with_connection do |conn|
        dt_migrate(conn, DtPrice)
        %w[10 11.0 10.00 12].each { |text| conn.exec("INSERT INTO dt_price (whole) VALUES (#{text})") }
        dt_old_default(conn, "dt_price", "whole")
        dt_migrate(conn, DtPrice)
        [10, 11, 12].map { |number| DtPrice.where(whole: BigDecimal.new(number)).count }.should eq([2, 1, 1])

        dt_migrate(conn, DtPrice)
        conn.scalar("SELECT COUNT(*) FROM prostore_migration").should eq(2)
      end
    end
  end

  next if backend.name == "postgres"

  describe "#{backend.name}: the text of decimals" do
    it "says which column has the same number twice, and changes nothing" do
      backend.with_connection do |conn|
        dt_migrate(conn, DtUnique)
        conn.exec("INSERT INTO dt_unique (price) VALUES ('10'), ('10.0')")
        dt_old_default(conn, "dt_unique", "price")
        expect_raises(Prostore::MigrationError, /dt_unique\.price.*same number/) { dt_migrate(conn, DtUnique) }
        dt_texts(conn, "dt_unique", "price").should eq(%w[10 10.0])

        conn.exec("DELETE FROM dt_unique WHERE price = '10'")
        dt_migrate(conn, DtUnique)
      end
    end

    it "normalizes the decimals of the given models" do
      backend.with_connection do |conn|
        dt_migrate(conn, DtPrice)
        ["7", "7.0", "+7.00", "1e3", "n/a", "0.00001"].each do |text|
          conn.exec("INSERT INTO dt_price (whole) VALUES ('#{text}')")
        end
        models = [DtPrice] of Prostore::Model.class
        Prostore.normalize_decimals(models, conn).should eq(4)
        dt_texts(conn, "dt_price", "whole").should eq(["7.0", "7.0", "7.0", "1000.0", "n/a", BigDecimal.new("0.00001").to_s])
        Prostore.normalize_decimals(models, conn).should eq(0)
      end
    end

    it "normalizes in chunks" do
      backend.with_connection do |conn|
        dt_migrate(conn, DtPrice)
        %w[1 2 1 2.0 1].each { |text| conn.exec("INSERT INTO dt_price (whole) VALUES ('#{text}')") }
        conn.exec("DELETE FROM dt_price WHERE id = 2")
        {1, 2, 4}.each do |size|
          conn.exec("UPDATE dt_price SET whole = '1' WHERE id <> 4")
          Prostore::Records.normalize_decimals(conn.adapter, conn.executor, "dt_price", "whole", size).should eq(3)
          dt_texts(conn, "dt_price", "whole").should eq(%w[1.0 1.0 2.0 1.0])
        end
      end
    end
  end
end

describe "Prostore::Records.decimal_default_sql" do
  it "changes only literals that SQLite stores differently from save" do
    {
      "10" => "'10.0'", "'1.50'" => "'1.5'", "-3" => "'-3.0'", "0.00001" => "'#{BigDecimal.new("0.00001")}'",
      "1234567890.1234567891" => "'1234567890.1234567891'",
      "9.99" => "9.99", "0.05" => "0.05", "-1.5" => "-1.5", "'9.99'" => "'9.99'",
      "NULL" => "NULL", "(1 + 2)" => "(1 + 2)", "CURRENT_TIMESTAMP" => "CURRENT_TIMESTAMP",
    }.each { |sql, expected| Prostore::Records.decimal_default_sql(sql).should eq(expected) }
    Prostore::Records.decimal_default_sql(nil).should be_nil
  end
end
