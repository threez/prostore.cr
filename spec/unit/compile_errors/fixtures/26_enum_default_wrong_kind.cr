# expect: must be a member such as Kind::X
require "../../../../src/prostore"

enum Kind
  A
end

class M < Prostore::Model
  field 1, :id, Int64, primary: true
  field 2, :kind, Kind, default: 0
end
