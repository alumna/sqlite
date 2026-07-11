# Alumna Backend changelog

## 1.2.0 - 2026-07-11

### Added
* **schema:** Native SQLite support for deeply nested unique constraints. By leveraging Alumna Backend v0.5.7, the adapter now automatically generates `CREATE UNIQUE INDEX` statements with `json_extract` for any nested hash field marked with `unique: true`.

### Changed
* **adapter:** The `patch` method now strictly validates columns against the flat `@columns_to_update` array, replacing the previous dot-notation tree-scanning logic. This ensures exact column matching with significantly less CPU overhead.

### Fixed
* **security:** Query parameters (`$select`, `$sort`, and `$filter`) referencing unknown fields are no longer silently ignored. They now explicitly trigger a `400 Bad Request`, preventing clients from bypassing intended filters.
* **resilience:** `cast_from_db` now safely rescues `Time::Format::Error` when encountering corrupt or legacy string dates in the database, mapping them to `nil` instead of crashing the process with a `500 Internal Server Error`.

### Performance
* **adapter:** `create` and `patch` operations now have optimized calculation their `Hash` and `Array` initial capacities, eliminating mid-flight memory reallocations.
* **query:** Increased the internal `String.build` capacity for SQL generation from 256 to 512 bytes, reducing buffer doubling on complex queries.

## 1.1.0 - 2026-07-10

### Added
* **schema:** Support for `nullable: true` traits. The adapter now explicitly and safely maps Crystal `Nil` to SQLite `NULL` during both reads and writes.
* **schema:** Proactive uniqueness enforcement. The adapter now intercepts `unique: true` and `.index(..., unique: true)` constraints, safely returning a `422 Unprocessable Entity` on duplicate records during `create`, `update`, and `patch` (matching the `MemoryAdapter` behavior), bypassing fatal SQL `500` exceptions.
* **schema:** Full support for single-field, compound, and nested JSON dot-notation unique constraints.
* **adapter:** Introduced `SqliteAdapter#create_indexes!`. A powerful boot-time helper that automatically reads the Alumna Schema and executes the required `CREATE INDEX` / `CREATE UNIQUE INDEX` statements natively in SQLite (fully supporting `json_extract` for nested fields).

### Changed
* **adapter:** `patch` now natively merges the incoming data with the existing record in-memory before validating unique constraints and saving, guaranteeing perfect compound constraint checks even on partial updates.
* **fix:** Database type coercion (`cast_from_db`) is now strictly panic-proof. It safely handles unexpected database states (e.g., a corrupt string in an integer column) without raising runtime `TypeCastError` or `ArgumentError` exceptions.

### Performance
* **sql:** The adapter now features a completely zero-allocation SQL query builder for the `find` method. `WHERE` clauses, `IN` conditions, and `ORDER BY` statements are streamed directly into the IO buffer.
* **memory:** Eliminated intermediate array and hash allocations across `create`, `update`, and `patch` by utilizing targeted iterations, capacity hints, and in-place mutations.
* **cache:** SQL uniqueness queries and compound key names are now pre-compiled entirely at initialization time, dropping hot-path overhead to near-zero.

## 1.0.0 - 2026-06-02

### Release and Changes
* **release:** Introducing SQLite Adapter for Alumna Backend
* **test:** CI/CD with Github Actions for automatic coverage report with Codecov
