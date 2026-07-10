require "alumna"
require "sqlite3"
require "json"

module Alumna
  class SqliteAdapter < Service
    getter db : DB::Database
    getter table_name : String

    @sch : Schema
    @select_all_sql : String
    @fetch_by_id_sql : String
    @delete_sql : String
    @update_sql : String
    @columns_to_update : Array(String)

    def initialize(@db : DB::Database, @table_name : String, schema : Schema? = nil)
      raise ArgumentError.new("SqliteAdapter requires a Schema to safely map types") unless schema
      @sch = schema

      # Pre-compute static SQL components at boot to completely eliminate
      # string allocations on standard GET, UPDATE, and DELETE requests.

      # Use .fields.map(&.name) since field_names Set was removed in Alumna v0.5.5
      cols = @sch.fields.map(&.name)
      cols.unshift("id") unless cols.includes?("id")
      @select_all_sql = cols.join(", ")

      @fetch_by_id_sql = "SELECT #{@select_all_sql} FROM #{@table_name} WHERE id = ? LIMIT 1"
      @delete_sql = "DELETE FROM #{@table_name} WHERE id = ?"

      @columns_to_update = cols.reject { |f| f == "id" }
      set_clause = @columns_to_update.map { |c| "#{c} = ?" }.join(", ")
      @update_sql = "UPDATE #{@table_name} SET #{set_clause} WHERE id = ?"

      super(schema)
    end

    # -------------------------------------------------------------------------
    # Schema Synchronization Helper
    # -------------------------------------------------------------------------

    # Reads the attached Schema and automatically creates indexes on the SQLite database.
    # It supports both standard columns and nested JSON dot-notation fields.
    def create_indexes! : Nil
      # 1. Single-field indexes (indexed: true, unique: true)
      @sch.fields.each do |fd|
        next unless fd.unique || fd.indexed

        # SQLite index names must be globally unique per database
        idx_name = "idx_#{@table_name}_#{fd.name.gsub(/[^a-zA-Z0-9_]/, '_')}"
        unique_str = fd.unique ? "UNIQUE " : ""
        db_col = extract_db_col(fd.name)

        query = "CREATE #{unique_str}INDEX IF NOT EXISTS #{idx_name} ON #{@table_name}(#{db_col})"
        @db.exec(query)
      end

      # 2. Compound indexes
      @sch.schema_indexes.each do |idx|
        idx_name = "idx_#{@table_name}_#{idx.fields.join("_").gsub(/[^a-zA-Z0-9_]/, '_')}"
        unique_str = idx.unique ? "UNIQUE " : ""
        db_cols = idx.fields.map { |f| extract_db_col(f) }.join(", ")

        query = "CREATE #{unique_str}INDEX IF NOT EXISTS #{idx_name} ON #{@table_name}(#{db_cols})"
        @db.exec(query)
      end
    end

    # -------------------------------------------------------------------------
    # Mappers: Bridging SQLite (DB::Any) to Alumna (AnyData)
    # -------------------------------------------------------------------------

    # Reads a DB::ResultSet into Alumna's AnyData hash, using the schema for coercion
    private def row_to_hash(rs : DB::ResultSet) : Hash(String, AnyData)
      record = {} of String => AnyData

      rs.column_names.each do |col_name|
        val = rs.read(DB::Any)
        next if val.nil?

        # Explicitly preserve the ID as a string, as Alumna expects
        if col_name == "id"
          record[col_name] = val.to_s
          next
        end

        fd = @sch.find_field(col_name)
        next unless fd # Ignore columns not defined in the schema

        record[col_name] = cast_from_db(val, fd.type)
      end

      record
    end

    # Coerces raw SQLite types into the native Crystal types Alumna expects
    private def cast_from_db(val : DB::Any, type : FieldType) : AnyData
      return nil if val.nil?

      case type
      when .bool?
        case val
        when Int    then val != 0
        when Bool   then val
        when String then val == "true" || val == "1"
        else             false
        end
      when .int?
        val.is_a?(Int) ? val.to_i64 : val.to_s.to_i64
      when .float?
        case val
        when Float64, Int then val.to_f64
        else                   val.to_s.to_f64
        end
      when .time?
        val.is_a?(Time) ? val : Time::Format::RFC_3339.parse(val.to_s)
      when .str?
        val.to_s
      when .array?, .hash?
        # Re-inflate complex structures stored as JSON text using the core helper
        val.is_a?(String) ? JsonHelper.from_string(val) : val.as(AnyData)
      when .any?
        # If the value is a string that looks like JSON, inflate it
        if val.is_a?(String) && (val.starts_with?('[') || val.starts_with?('{'))
          JsonHelper.from_string(val)
        else
          val.as(AnyData)
        end
      else
        # Bytes, etc.
        val.as(AnyData)
      end
    end

    # Prepares AnyData for SQLite insertion
    private def cast_to_db(val : AnyData) : DB::Any
      case val
      when Nil
        nil
      when Bool
        val ? 1 : 0
      when Time
        Time::Format::RFC_3339.format(val)
      when Array, Hash
        # Flatten nested data into JSON text using the core helper
        JsonHelper.to_string(val.as(AnyData))
      else
        # Valid DB::Any primitives
        val.as(DB::Any)
      end
    end

    # -------------------------------------------------------------------------
    # Helper Methods
    # -------------------------------------------------------------------------

    private def fetch_by_id(id : String) : Hash(String, AnyData)?
      @db.query(@fetch_by_id_sql, id) do |rs|
        return row_to_hash(rs) if rs.move_next
      end
      nil
    end

    # Safely escapes dot-notation fields into SQLite JSON extraction expressions
    private def extract_db_col(field : String) : String
      if field.includes?('.')
        parts = field.split('.', 2)
        "json_extract(#{parts[0]}, '$.#{parts[1]}')"
      else
        field
      end
    end

    # Fast in-memory field traversal for validating the currently merging record
    private def extract_value(rec : Hash(String, AnyData), field : String) : AnyData
      return rec[field]? if rec.has_key?(field)

      current : AnyData = rec
      start = 0

      loop do
        dot = field.index('.', start)
        part = dot ? field[start...dot] : field[start..]
        return nil unless current.is_a?(Hash(String, AnyData))
        current = current[part]?
        break unless dot
        return nil if current.nil?
        start = dot + 1
      end
      current
    end

    # -------------------------------------------------------------------------
    # Uniqueness Constraints
    # -------------------------------------------------------------------------

    private def check_unique(record : Hash(String, AnyData), skip_id : String? = nil) : ServiceError?
      # 1. Check single-field unique constraints
      @sch.fields.each do |fd|
        next unless fd.unique
        val = extract_value(record, fd.name)
        next if val.nil?

        if db_has_duplicate?([fd.name], [val], skip_id)
          return ServiceError.unprocessable("Unique constraint violation", {fd.name => "already exists"} of String => AnyData)
        end
      end

      # 2. Check compound unique constraints
      @sch.schema_indexes.each do |idx|
        next unless idx.unique

        vals = idx.fields.map { |f| extract_value(record, f) }
        next if vals.any?(&.nil?)

        if db_has_duplicate?(idx.fields, vals, skip_id)
          key_name = idx.fields.join("_")
          return ServiceError.unprocessable("Unique constraint violation", {key_name => "already exists"} of String => AnyData)
        end
      end

      nil
    end

    private def db_has_duplicate?(fields : Array(String), vals : Array(AnyData), skip_id : String?) : Bool
      where_clauses = [] of String
      args = [] of DB::Any

      fields.zip(vals) do |field, val|
        db_col = extract_db_col(field)
        where_clauses << "#{db_col} = ?"
        args << cast_to_db(val)
      end

      if skip_id
        where_clauses << "id != ?"
        args << skip_id
      end

      query = "SELECT 1 FROM #{@table_name} WHERE #{where_clauses.join(" AND ")} LIMIT 1"

      duplicate_found = false
      @db.query(query, args: args) do |rs|
        duplicate_found = true if rs.move_next
      end
      duplicate_found
    end

    # -------------------------------------------------------------------------
    # Core Service Methods
    # -------------------------------------------------------------------------

    def get(ctx : RuleContext) : Hash(String, AnyData)? | ServiceError
      id = ctx.id
      return nil unless id
      fetch_by_id(id)
    end

    def create(ctx : RuleContext) : Hash(String, AnyData) | ServiceError
      # Check Uniqueness constraints against the database
      if err = check_unique(ctx.data)
        return err
      end

      record = {} of String => AnyData

      # Only process keys that actually exist in our Schema (prevent SQL Injection)
      valid_keys = ctx.data.keys.select { |k| k != "id" && @sch.find_field(k) }

      if valid_keys.empty?
        # SQLite syntax for an empty insert
        result = @db.exec("INSERT INTO #{@table_name} DEFAULT VALUES")
      else
        placeholders = Array.new(valid_keys.size, "?").join(", ")
        col_names = valid_keys.join(", ")
        args = [] of DB::Any

        valid_keys.each do |k|
          val = ctx.data[k]
          args << cast_to_db(val)
          record[k] = val # Populate the returning record
        end

        query = "INSERT INTO #{@table_name} (#{col_names}) VALUES (#{placeholders})"
        result = @db.exec(query, args: args)
      end

      # Inject the auto-generated ID back into our returning record
      record["id"] = result.last_insert_id.to_s
      record
    end

    def remove(ctx : RuleContext) : Nil | ServiceError
      id = ctx.id
      return ServiceError.bad_request("ID required for remove") unless id

      result = @db.exec(@delete_sql, id)

      return ServiceError.not_found if result.rows_affected == 0
      nil
    end

    def find(ctx : RuleContext) : Array(Hash(String, AnyData)) | ServiceError
      q = ctx.query
      filters = q.typed_filters(schema)
      return filters if filters.is_a?(ServiceError)

      where_clauses = [] of String
      args = [] of DB::Any

      # 1. Build WHERE clauses
      filters.each do |field, conditions|
        fd = @sch.find_field(field)
        next unless fd

        db_field = extract_db_col(field)
        is_array = fd.type.array?

        conditions.each do |cond|
          op_sql = case cond.op
                   when .eq?  then "="
                   when .ne?  then "!="
                   when .gt?  then ">"
                   when .gte? then ">="
                   when .lt?  then "<"
                   when .lte? then "<="
                   when .in?  then "IN"
                   when .nin? then "NOT IN"
                   else            "="
                   end

          if cond.op.in? || cond.op.nin?
            arr = cond.value.as(Array(AnyData))
            placeholders = Array.new(arr.size, "?").join(", ")
            where_clauses << "#{db_field} #{op_sql} (#{placeholders})"
            arr.each { |v| args << cast_to_db(v) }
          elsif is_array && cond.op.eq?
            where_clauses << "EXISTS (SELECT 1 FROM json_each(#{db_field}) WHERE value = ?)"
            args << cast_to_db(cond.value)
          elsif is_array && cond.op.ne?
            where_clauses << "NOT EXISTS (SELECT 1 FROM json_each(#{db_field}) WHERE value = ?)"
            args << cast_to_db(cond.value)
          else
            where_clauses << "#{db_field} #{op_sql} ?"
            args << cast_to_db(cond.value)
          end
        end
      end

      # 2. Build the final SQL string safely
      query = String.build do |sql|
        # SELECT
        if fields = q.select
          base = fields.includes?("id") ? fields : ["id"] + fields
          valid_selects = base.select { |c| c == "id" || @sch.find_field(c) }
          sql << "SELECT " << valid_selects.join(", ")
        else
          sql << "SELECT " << @select_all_sql
        end

        sql << " FROM " << @table_name

        sql << " WHERE " << where_clauses.join(" AND ") unless where_clauses.empty?

        # ORDER BY
        if sort = q.sort
          sort_clauses = sort.compact_map do |(f, dir)|
            dir_sql = dir == 1 ? "ASC" : "DESC"
            if f.includes?('.')
              next unless @sch.find_field(f)
              "#{extract_db_col(f)} #{dir_sql}"
            else
              next unless f == "id" || @sch.find_field(f)
              "#{f} #{dir_sql}"
            end
          end
          sql << " ORDER BY " << sort_clauses.join(", ") unless sort_clauses.empty?
        end

        # LIMIT and OFFSET
        if limit = q.limit
          sql << " LIMIT " << limit
        elsif q.skip
          sql << " LIMIT -1" # SQLite trick: requires LIMIT to use OFFSET
        end

        if skip = q.skip
          sql << " OFFSET " << skip
        end
      end

      # 3. Execute and map results
      results = [] of Hash(String, AnyData)
      @db.query(query, args: args) do |rs|
        rs.each { results << row_to_hash(rs) }
      end

      results
    end

    def update(ctx : RuleContext) : Hash(String, AnyData) | ServiceError
      id = ctx.id
      return ServiceError.bad_request("ID required for update") unless id

      record = ctx.data.dup
      record["id"] = id

      if err = check_unique(record, skip_id: id)
        return err
      end

      args = [] of DB::Any
      @columns_to_update.each do |col|
        val = record[col]?
        args << cast_to_db(val) # Properly translates nil to NULL in SQLite
      end
      args << id

      result = @db.exec(@update_sql, args: args)

      return ServiceError.not_found if result.rows_affected == 0

      record
    end

    def patch(ctx : RuleContext) : Hash(String, AnyData) | ServiceError
      id = ctx.id
      return ServiceError.bad_request("ID required for patch") unless id

      # Fetch existing record to ensure compound unique constraints can be properly validated
      # against the merged data state, even if the patch payload only supplies 1 field.
      existing = fetch_by_id(id)
      return ServiceError.not_found unless existing

      record_patch = ctx.data.dup
      record_patch.delete("id")

      columns = record_patch.keys
      return existing if columns.empty?

      columns.each do |col|
        return ServiceError.bad_request("Unknown column: #{col}") unless @sch.find_field(col)
      end

      merged = existing.merge(record_patch)

      if err = check_unique(merged, skip_id: id)
        return err
      end

      set_clause = columns.map { |c| "#{c} = ?" }.join(", ")
      args = [] of DB::Any
      columns.each { |col| args << cast_to_db(record_patch[col]) }
      args << id

      query = "UPDATE #{@table_name} SET #{set_clause} WHERE id = ?"
      result = @db.exec(query, args: args)

      return ServiceError.not_found if result.rows_affected == 0

      # Return the fully merged record representation
      fetch_by_id(id) || ServiceError.internal("Record not found after patch")
    end
  end
end
