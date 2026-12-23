# expect: must be a String
require "../../../../src/prostore"

class M < Prostore::Model
  field 1, :id, Int64, primary: true
  field 2, :n, Int64
  search_index 1, [:n]
end
