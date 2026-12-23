require "./spec_helper"

# pluck, min, max, sum and avg.

enum AgKind
  Small
  VeryLarge
end

private class AgShop < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

private class AgSale < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :units, Int32
  field 4, :total, Int64
  field 5, :weight, Float64
  field 6, :price, BigDecimal
  field 7, :token, UUID
  field 8, :kind, AgKind, naming: :snake_case
  field 9, :rank, AgKind, as: :int
  field 10, :tags, Array(String)
  field 11, :data, JSON::Any
  field 12, :active, Bool
  field 13, :sold_at, Time
  field 14, :note, String?
  field 15, :shop_id, Int64?
  foreign_key 1, [:shop_id], references: AgShop
end

private AG_TOKEN = UUID.new("5b5a9b5e-7e0c-4b0e-9c58-0f1c6d1f2a3b")

private def ag_sale(name : String, units : Int32, price : String, note : String? = nil, shop : AgShop? = nil) : AgSale
  sale = AgSale.new
  sale.name = name
  sale.units = units
  sale.total = units.to_i64 * 10
  sale.weight = units / 2
  sale.price = BigDecimal.new(price)
  sale.token = AG_TOKEN
  sale.kind = units > 5 ? AgKind::VeryLarge : AgKind::Small
  sale.rank = sale.kind
  sale.tags = [name]
  sale.data = JSON.parse(%({"n": #{units}}))
  sale.active = units > 5
  sale.sold_at = Time.utc(2026, 1, units)
  sale.note = note
  sale.shop_id = shop.try(&.id)
  sale
end

private def with_sales(backend, &)
  backend.with_connection do |conn|
    Prostore.migrate(conn, [AgShop, AgSale] of Prostore::Model.class)
    shop = AgShop.new
    shop.name = "shop"
    shop.save
    AgSale.insert_all([ag_sale("a", 1, "9.50", "x"), ag_sale("b", 2, "10.25", shop: shop), ag_sale("c", 9, "1")])
    yield conn
  end
end

BACKENDS.each do |backend|
  describe "#{backend.name}: pluck" do
    it "reads one field of every type" do
      with_sales(backend) do
        sales = AgSale.all.order_by(:id)
        sales.pluck(:name, as: String).should eq(["a", "b", "c"])
        sales.pluck(:units, as: Int32).should eq([1, 2, 9])
        sales.pluck(:units, as: Int64).should eq([1_i64, 2_i64, 9_i64])
        sales.pluck(:weight, as: Float64).should eq([0.5, 1.0, 4.5])
        sales.pluck(:price, as: BigDecimal).should eq([BigDecimal.new("9.5"), BigDecimal.new("10.25"), BigDecimal.new(1)])
        sales.pluck(:token, as: UUID).uniq!.should eq([AG_TOKEN])
        sales.pluck(:kind, as: AgKind).should eq([AgKind::Small, AgKind::Small, AgKind::VeryLarge])
        sales.pluck(:kind, as: String).last.should eq("very_large")
        sales.pluck(:rank, as: AgKind).last.should eq(AgKind::VeryLarge)
        sales.pluck(:tags, as: Array(String)).should eq([["a"], ["b"], ["c"]])
        sales.pluck(:data, as: JSON::Any).map(&.["n"].as_i).should eq([1, 2, 9])
        sales.pluck(:active, as: Bool).should eq([false, false, true])
        sales.pluck(:sold_at, as: Time).first.should eq(Time.utc(2026, 1, 1))
      end
    end

    it "handles NULL, conditions, paging and joins" do
      with_sales(backend) do
        AgSale.all.order_by(:id).pluck(:note, as: String?).should eq(["x", nil, nil])
        expect_raises(Prostore::Error, /note is NULL in some rows/) { AgSale.all.pluck(:note, as: String) }
        AgSale.where(units: 2..).order_by(:units, desc: true).limit(1).pluck(:name, as: String).should eq(["c"])
        AgSale.all.joins(AgShop).pluck("name", as: String).should eq(["b"])
        AgSale.where(name: "none").pluck(:name, as: String).should be_empty
      end
    end

    it "rejects unknown fields and wrong types" do
      with_sales(backend) do
        expect_raises(Prostore::Error, /no field nope/) { AgSale.all.pluck(:nope, as: String) }
        expect_raises(Prostore::Error, /not an enum/) { AgSale.all.pluck(:units, as: AgKind) }
        expect_raises(Prostore::Error, /cannot be read as Int64/) { AgSale.all.pluck(:weight, as: Int64) }
      end
    end
  end

  describe "#{backend.name}: aggregates" do
    it "computes sum, avg, min and max" do
      with_sales(backend) do
        AgSale.all.sum(:units, as: Int32).should eq(12)
        AgSale.all.sum(:total, as: Int64).should eq(120_i64)
        AgSale.all.sum(:weight, as: Float64).should eq(6.0)
        AgSale.all.avg(:units).should eq(4.0)
        AgSale.all.avg(:price).not_nil!.should be_close(6.9167, 0.001)
        AgSale.all.min(:units, as: Int32).should eq(1)
        AgSale.all.max(:total, as: Int64).should eq(90)
        AgSale.all.max(:name, as: String).should eq("c")
        AgSale.all.max(:sold_at, as: Time).should eq(Time.utc(2026, 1, 9))
        AgSale.all.max(:rank, as: AgKind).should eq(AgKind::VeryLarge)
      end
    end

    it "handles no rows, conditions, order, paging and joins" do
      with_sales(backend) do
        none = AgSale.where(name: "none")
        none.sum(:units, as: Int64).should eq(0)
        none.avg(:units).should be_nil
        none.max(:units, as: Int32).should be_nil

        sales = AgSale.all.order_by(:units, desc: true)
        sales.sum(:units, as: Int64).should eq(12)
        sales.limit(2).sum(:units, as: Int64).should eq(11)
        sales.offset(1).max(:units, as: Int32).should eq(2)
        AgSale.where(active: false).sum(:units, as: Int64).should eq(3)
        AgSale.all.joins(AgShop).sum(:units, as: Int64).should eq(2)
      end
    end

    it "computes decimals exactly or refuses" do
      with_sales(backend) do |conn|
        if conn.adapter.orders_decimals?
          AgSale.all.sum(:price, as: BigDecimal).should eq(BigDecimal.new("20.75"))
          AgSale.all.max(:price, as: BigDecimal).should eq(BigDecimal.new("10.25"))
        else
          expect_raises(Prostore::Error, /pluck\(:price, as: BigDecimal\)/) { AgSale.all.sum(:price, as: BigDecimal) }
          expect_raises(Prostore::Error, /cannot order/) { AgSale.all.max(:price, as: BigDecimal) }
        end
        AgSale.all.pluck(:price, as: BigDecimal).sum.should eq(BigDecimal.new("20.75"))
      end
    end

    it "rejects fields without numbers or order" do
      with_sales(backend) do
        expect_raises(Prostore::Error, /not a number/) { AgSale.all.sum(:name, as: Int64) }
        expect_raises(Prostore::Error, /not a number/) { AgSale.all.avg(:active) }
        expect_raises(Prostore::Error, /cannot order/) { AgSale.all.max(:kind, as: AgKind) }
        expect_raises(Prostore::Error, /cannot order/) { AgSale.all.min(:token, as: UUID) }
      end
    end
  end
end
