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

# LnMeasurement with other index names.
private class LnRenamed < Prostore::Model
  table_name "ln_environment_measurement"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :measurement_station_identifier, String
  field 3, :measurement_recorded_day, String
  field 4, :measurement_recorded_hour, String
  field 5, :current_measurement_processing_state, LnState
  # Swapped below.
  index 1, [:measurement_station_identifier, :measurement_recorded_day], name: "ln_b"
  index 2, [:measurement_station_identifier, :measurement_recorded_hour], unique: true, name: "ln_a"
end

private class LnRenamedBefore < Prostore::Model
  table_name "ln_environment_measurement"
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :measurement_station_identifier, String
  field 3, :measurement_recorded_day, String
  field 4, :measurement_recorded_hour, String
  field 5, :current_measurement_processing_state, LnState
  index 1, [:measurement_station_identifier, :measurement_recorded_day], name: "ln_a"
  index 2, [:measurement_station_identifier, :measurement_recorded_hour], unique: true, name: "ln_b"
end

private LN_PREFIX = "ln_environment_measurement_measurement_station_identifier_measurement_recorded_"

private def ln_indexes(conn)
  conn.adapter.introspect_table("ln_environment_measurement").indexes
    .map { |index| {index.name, index.columns.last, index.unique} }.sort_by!(&.[1])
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

    it "repairs indexes that an older version created" do
      backend.with_connection do |conn|
        ln_migrate(conn, LnMeasurement)
        expected = ln_indexes(conn)
        expected.map(&.[0].bytesize).should eq([63, 63])

        # Older versions used the full names. PostgreSQL cut them, and did not
        # create the second index because the name was taken.
        expected.each_with_index(1) do |(name, column, _), tag|
          full_name = "#{LN_PREFIX}#{column.split('_').last}_idx"
          backend.exec(conn, "UPDATE prostore_schema SET current_name = ? WHERE kind = 'index' AND tag = ?", full_name, tag)
          if backend.name == "postgres"
            conn.exec(tag == 1 ? %(ALTER INDEX "#{name}" RENAME TO "#{full_name}") : %(DROP INDEX "#{name}"))
          else
            conn.exec(%(DROP INDEX "#{name}"))
            conn.exec(%(CREATE #{"UNIQUE " if tag == 2}INDEX "#{full_name}" ON ln_environment_measurement ) +
                      "(measurement_station_identifier, #{column})")
          end
        end

        3.times { ln_migrate(conn, LnMeasurement) }
        ln_indexes(conn).should eq(expected)
        ln_migrations(conn).should eq(2)
      end
    end

    it "creates a missing index under its new name" do
      backend.with_connection do |conn|
        ln_migrate(conn, LnRenamedBefore)
        conn.exec("DROP INDEX ln_a")
        2.times { ln_migrate(conn, LnRenamed) }
        ln_indexes(conn).should eq([
          {"ln_b", "measurement_recorded_day", false},
          {"ln_a", "measurement_recorded_hour", true},
        ])
        ln_migrations(conn).should eq(2)
      end
    end

    next unless backend.name == "postgres"

    it "adds enum members if an older version created the constraint" do
      backend.with_connection do |conn|
        ln_migrate(conn, LnMeasurement)
        full_name = "ln_environment_measurement_current_measurement_processing_state_enum_chk"
        short = Prostore::Schema::Identifier.shorten(full_name.rchop("_enum_chk"), "_enum_chk")
        conn.exec(%(ALTER TABLE ln_environment_measurement RENAME CONSTRAINT "#{short}" TO "#{full_name}"))
        ln_migrate(conn, LnMeasurementWide)
        count = conn.scalar("SELECT COUNT(*) FROM pg_constraint WHERE contype = 'c' AND conrelid = 'ln_environment_measurement'::regclass")
        count.should eq(1)
      end
    end
  end
end
