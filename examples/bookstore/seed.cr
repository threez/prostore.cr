#!/usr/bin/env crystal
# Seeds examples/bookstore/bookstore.sqlite3, migrated through prostore's own
# migration runner (so the prostore_schema bookkeeping table exists), with
# columns that exercise every RecordDetail editor kind: bool, enum_string,
# enum_int, @[Flags], a single-column FK, and free text.
#
# Usage:
#   crystal run examples/bookstore/seed.cr
#   DATABASE_URL=sqlite3://examples/bookstore/bookstore.sqlite3 bin/prostore browse
#
# Or just `make example-bookstore`, which does both.

require "../../src/prostore"

enum BookStatus
  Draft
  Published
  Archived
end

enum BookTier
  Bronze
  Silver =  5
  Gold   = 10
end

@[Flags]
enum BookPerms
  Read  =  1
  Write =  2
  Admin =  8
  Owner = 32
end

class Author < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
  field 3, :bio, String?
end

class Publisher < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :name, String
end

class Book < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :title, String
  field 3, :active, Bool
  field 4, :status, BookStatus       # enum_string
  field 5, :tier, BookTier, as: :int # enum_int
  field 6, :perms, BookPerms         # enum_int + flags, non-contiguous values
  field 7, :pages, Int32?
  field 8, :notes, String?

  foreign_key 1, [:author_id], references: Author
  field 9, :author_id, Int64?

  foreign_key 2, [:publisher_id], references: Publisher
  field 10, :publisher_id, Int64?
  field 11, :published_at, Time?
  field 12, :price, BigDecimal?
  field 13, :details, JSON::Any?
  field 14, :cover, Bytes?

  # Full-text search, e.g. `Book.search("compile*")`
  search_index 1, [:title, :notes], language: :english
end

class Review < Prostore::Model
  field 1, :id, Int64, primary: true, auto_increment: true
  field 2, :book_id, Int64
  field 3, :stars, Int32
  field 4, :body, String
  search_index 1, [:body], language: :english
  foreign_key 1, [:book_id], references: Book, on_delete: :cascade
end

path = ARGV[0]? || File.join(__DIR__, "bookstore.sqlite3")
File.delete(path) if File.exists?(path)

conn = Prostore.connect("sqlite3://#{path}")
begin
  Prostore::Migration::Runner.migrate(conn, [Author, Publisher, Book, Review] of Prostore::Model.class)

  ada = Author.allocate
  ada.name = "Ada Lovelace"
  ada.bio = "Mathematician and writer, wrote the first published algorithm."
  ada.save

  alan = Author.allocate
  alan.name = "Alan Turing"
  alan.bio = nil
  alan.save

  notes = Book.allocate
  notes.title = "Notes on the Analytical Engine"
  notes.active = true
  notes.status = BookStatus::Published
  notes.tier = BookTier::Gold
  notes.perms = BookPerms::Read | BookPerms::Write | BookPerms::Owner # = 35, non-contiguous
  notes.pages = 120
  notes.notes = "A long note that should soft-wrap across several display rows " \
                "once it exceeds the value column width, so you can see the " \
                "wrap-continuation marker in both display and edit mode."
  notes.author_id = ada.id
  notes.save

  computable = Book.allocate
  computable.title = "On Computable Numbers"
  computable.active = false
  computable.status = BookStatus::Draft
  computable.tier = BookTier::Bronze
  computable.perms = BookPerms::None
  computable.pages = nil
  computable.notes = nil
  computable.author_id = alan.id
  computable.save

  press = Publisher.new
  press.name = "Analytical Press"
  press.save
  notes.publisher_id = press.id
  notes.published_at = Time.utc(1843, 9, 1)
  notes.price = BigDecimal.new("19.90")
  notes.details = JSON.parse(%({"isbn": 9007199254740993, "formats": ["print", "audio"]}))
  notes.cover = Bytes[0x89, 0x50, 0x4e, 0x47]
  notes.save

  [5, 4].each do |stars|
    review = Review.new
    review.book_id = notes.id
    review.stars = stars
    review.body = stars == 5 ? "Ahead of its time." : "Too few pictures, but <b>brilliant</b>."
    review.save
  end

  # Enough books for several pages.
  grace = Author.new
  grace.name = "Grace Hopper"
  grace.save
  topics = [
    "The compiler learns to optimize loops, and the first program runs twice as fast.",
    "A moth in relay 70 stops the machine. The debugging took all night.",
    "How subroutines were collected in a notebook, long before there were libraries.",
    "Compiling a program from words instead of numbers: nobody believed it would work.",
    "Letters about naming variables, and why dates need four digits.",
    "Nanoseconds, explained with pieces of wire that students could take home.",
  ]
  Book.insert_all((1..120).map do |number|
    book = Book.new
    book.title = "Compiler Diary, Volume #{number}"
    book.active = number % 3 != 0
    book.status = BookStatus.new(number % 3)
    book.tier = BookTier::Silver
    book.perms = BookPerms::Read
    book.pages = 100 + number * 7 % 90
    book.notes = topics[number % topics.size] if number % 4 != 0
    book.author_id = grace.id
    book.publisher_id = press.id
    book
  end)

  puts "Seeded #{path}"
ensure
  conn.close
end
