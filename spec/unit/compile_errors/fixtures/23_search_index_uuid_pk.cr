# expect: requires an Int32 or Int64 primary key
require "../../../../src/prostore"

class M < Prostore::Model
  field 1, :id, UUID, primary: true
  field 2, :body, String
  search_index 1, [:body]
end
