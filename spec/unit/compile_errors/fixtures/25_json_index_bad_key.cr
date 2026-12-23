# expect: must not contain quotes
require "../../../../src/prostore"

class M < Prostore::Model
  field 1, :id, Int64, primary: true
  field 2, :data, JSON::Any
  json_index 1, :data, ["a\"b"]
end
