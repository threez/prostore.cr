require "./spec_helper"

# PostgreSQL cuts names after 63 bytes.

enum LnState
  Open
  Closed
end

enum LnStateWide
  Open
  Closed
  Archived
end

private class LnMeasurement < Prostore::Model
  table_name "ln_environment_measurement"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :measurement_station_identifier, String
  field 3, :measurement_recorded_day, String
  field 4, :measurement_recorded_hour, String
  field 5, :current_measurement_processing_state, LnState
  index 1, [:measurement_station_identifier, :measurement_recorded_day]
  # The first 63 bytes of the name are the same.
  index 2, [:measurement_station_identifier, :measurement_recorded_hour], unique: true
end

private class LnMeasurementWide < Prostore::Model
  table_name "ln_environment_measurement"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :measurement_station_identifier, String
  field 3, :measurement_recorded_day, String
  field 4, :measurement_recorded_hour, String
  field 5, :current_measurement_processing_state, LnStateWide
  index 1, [:measurement_station_identifier, :measurement_recorded_day]
  index 2, [:measurement_station_identifier, :measurement_recorded_hour], unique: true
end

private class LnSingle < Prostore::Model
  table_name "ln_single"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :a_rather_long_column_name_for_the_first_part, String
  field 3, :another_long_column_name, String
  index 1, [:a_rather_long_column_name_for_the_first_part, :another_long_column_name]
end

private def ln_migrate(conn, model : Prostore::Model.class)
  Prostore.migrate(conn, [model] of Prostore::Model.class)
end

private def ln_migrations(conn) : Int64
  conn.scalar("SELECT COUNT(*) FROM prostore_migration").as(Int64)
end

BACKENDS.each do |backend|
  describe "#{backend.name}: long names" do
    it "does not take an index with a long name for missing" do
      backend.with_connection do |conn|
        3.times { ln_migrate(conn, LnSingle) }
        ln_migrations(conn).should eq(1)
        conn.adapter.introspect_table("ln_single").indexes.size.should eq(1)
      end
    end

    it "keeps long names that start the same apart" do
      backend.with_connection do |conn|
        3.times { ln_migrate(conn, LnMeasurement) }
        ln_migrations(conn).should eq(1)
        conn.adapter.introspect_table("ln_environment_measurement").indexes.size.should eq(2)
      end
    end

    it "adds enum members to a column with a long name" do
      backend.with_connection do |conn|
        ln_migrate(conn, LnMeasurement)
        ln_migrate(conn, LnMeasurementWide)
        row = LnMeasurementWide.new
        row.measurement_station_identifier = "s"
        row.measurement_recorded_day = "1"
        row.measurement_recorded_hour = "2"
        row.current_measurement_processing_state = LnStateWide::Archived
        row.save
        LnMeasurementWide.all.count.should eq(1)
      end
    end
  end
end
