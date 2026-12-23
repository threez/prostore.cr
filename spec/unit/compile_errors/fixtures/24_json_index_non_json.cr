# expect: must be a JSON::Any
require "../../../../src/prostore"

class M < Prostore::Model
  field 1, :id, Int64, primary: true
  field 2, :body, String
  json_index 1, :body, [:a]
end
