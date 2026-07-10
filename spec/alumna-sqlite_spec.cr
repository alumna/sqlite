require "alumna/testing"
require "./spec_helper"
require "../src/alumna-sqlite"
require "db"

FILE_PATH = "./alumna_test.db"
SHARED_DB = DB.open("sqlite3://" + FILE_PATH)

Alumna::Testing::AdapterSuite.run("Alumna::SqliteAdapter") do
  # Completely wipe and recreate the table before EVERY test
  # to guarantee AUTOINCREMENT starts at 1
  SHARED_DB.exec("DROP TABLE IF EXISTS adapter_test")

  # Notice the humane, readable column names mirroring our AdapterSuite!
  SHARED_DB.exec("
    CREATE TABLE adapter_test (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      name TEXT, role TEXT, age INTEGER, rating REAL, active INTEGER,
      created TEXT, user TEXT, tags TEXT, score INTEGER, price REAL,
      order_index INTEGER, category TEXT, is_published INTEGER, blob BLOB, status TEXT, grade TEXT,
      title TEXT, sequence TEXT, first_name TEXT, last_name TEXT, view_count INTEGER, metadata
    )
  ")

  schema = Alumna::Schema.new(strict: false)
    .str("role").str("name").str("grade").str("status")
    .int("age").float("rating").bool("active").time("created")
    .hash("user") { |u| u.str("name"); u.int("age") }
    .array("tags", of: :str)
    .int("score").float("price").int("order_index").str("category").bool("is_published").bytes("blob")
    .str("title", required: false).str("sequence", required: false)
    .str("first_name", required: false).str("last_name", required: false)
    .int("view_count", required: false).any("metadata", nullable: true, required: false)

  Alumna::SqliteAdapter.new(SHARED_DB, "adapter_test", schema)
end

Spec.after_suite do
  File.delete(FILE_PATH) if File.exists?(FILE_PATH)
end
