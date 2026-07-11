require "alumna"
require "sqlite3"
require "json"

# version 1.2.0
module Alumna
  class SqliteAdapter < Service
    SAFE_NAME_RE = /[^a-zA-Z0-9_]/

    getter db : DB::Database
    getter table_name : String

    @sch : Schema
    @select_all_sql : String
    @fetch_by_id_sql : String
    @delete_sql : String
    @update_sql : String
    @insert_sql : String
    @columns_to_update : Array(String)

    # Pre-computed fetch metadata
    @fetch_col_names : Array(String)
    @fetch_col_fds : Array(FieldDescriptor?)

    # Pre-compiled SQL strings and keys for uniqueness checks
    @unique_fields : Array({String, FieldDescriptor})
    @indexed_fields : Array({String, FieldDescriptor})

    @unique_sqls_no_skip : Array(String)
    @unique_sqls_with_skip : Array(String)

    @unique_compound_indexes : Array(IndexDef)
    @compound_sqls_no_skip : Array(String)
    @compound_sqls_with_skip : Array(String)
    @compound_key_names : Array(String)
    @max_compound_fields : Int32

    def initialize(@db : DB::Database, @table_name : String, schema : Schema? = nil)
      raise ArgumentError.new("SqliteAdapter requires a Schema to safely map types") unless schema
      @sch = schema

      cols = Array(String).new(initial_capacity: @sch.fields.size + 1)
      cols << "id"
      @sch.fields.each { |fd| cols << fd.name unless fd.name == "id" }

      @select_all_sql = cols.join(", ")

      @fetch_col_names = cols
      @fetch_col_fds = cols.map { |c| c == "id" ? nil : @sch.find_field(c) }

      @fetch_by_id_sql = "SELECT #{@select_all_sql} FROM #{@table_name} WHERE id = ? LIMIT 1"
      @delete_sql = "DELETE FROM #{@table_name} WHERE id = ?"

      @columns_to_update = cols[1..]

      set_clause = String.build do |io|
        @columns_to_update.each_with_index do |c, i|
          io << ", " if i > 0
          io << c << " = ?"
        end
      end
      @update_sql = "UPDATE #{@table_name} SET #{set_clause} WHERE id = ?"

      placeholders = String.build do |io|
        @columns_to_update.size.times do |i|
          io << ", " if i > 0
          io << "?"
        end
      end
      @insert_sql = "INSERT INTO #{@table_name} (#{@columns_to_update.join(", ")}) VALUES (#{placeholders})"

      @unique_fields = @sch.unique_fields
      @indexed_fields = @sch.indexed_fields

      @unique_sqls_no_skip = Array(String).new(initial_capacity: @unique_fields.size)
      @unique_sqls_with_skip = Array(String).new(initial_capacity: @unique_fields.size)

      @unique_fields.each do |(path, fd)|
        db_col = extract_db_col(path)
        @unique_sqls_no_skip << "SELECT 1 FROM #{@table_name} WHERE #{db_col} = ? LIMIT 1"
        @unique_sqls_with_skip << "SELECT 1 FROM #{@table_name} WHERE #{db_col} = ? AND id != ? LIMIT 1"
      end

      @unique_compound_indexes = @sch.schema_indexes.select(&.unique)
      @compound_key_names = @unique_compound_indexes.map { |idx| idx.fields.join("_") }
      @max_compound_fields = @unique_compound_indexes.max_of?(&.fields.size) || 0

      @compound_sqls_no_skip = @unique_compound_indexes.map do |idx|
        where = String.build do |io|
          idx.fields.each_with_index do |f, i|
            io << " AND " if i > 0
            io << extract_db_col(f) << " = ?"
          end
        end
        "SELECT 1 FROM #{@table_name} WHERE #{where} LIMIT 1"
      end

      @compound_sqls_with_skip = @unique_compound_indexes.map do |idx|
        where = String.build do |io|
          idx.fields.each_with_index do |f, i|
            io << " AND " if i > 0
            io << extract_db_col(f) << " = ?"
          end
          io << " AND id != ?"
        end
        "SELECT 1 FROM #{@table_name} WHERE #{where} LIMIT 1"
      end

      super(schema)
    end

    # -------------------------------------------------------------------------
    # Schema Synchronization Helper
    # -------------------------------------------------------------------------

    def create_indexes! : Nil
      @indexed_fields.each do |(path, fd)|
        idx_name = "idx_#{@table_name}_#{path.gsub(SAFE_NAME_RE, '_')}"
        unique_str = fd.unique ? "UNIQUE " : ""
        db_col = extract_db_col(path)
        @db.exec("CREATE #{unique_str}INDEX IF NOT EXISTS #{idx_name} ON #{@table_name}(#{db_col})")
      end

      @sch.schema_indexes.each do |idx|
        idx_name = "idx_#{@table_name}_#{idx.fields.join("_").gsub(SAFE_NAME_RE, '_')}"
        unique_str = idx.unique ? "UNIQUE " : ""
        db_cols = idx.fields.map { |f| extract_db_col(f) }.join(", ")
        @db.exec("CREATE #{unique_str}INDEX IF NOT EXISTS #{idx_name} ON #{@table_name}(#{db_cols})")
      end
    end

    # -------------------------------------------------------------------------
    # Mappers: Bridging SQLite (DB::Any) to Alumna (AnyData)
    # -------------------------------------------------------------------------

    # Shared row mapper to prevent code duplication
    private def map_row(rs : DB::ResultSet, col_names : Array(String), col_fds : Array(FieldDescriptor?), id_idx : Int32) : Hash(String, AnyData)
      record = Hash(String, AnyData).new(initial_capacity: col_names.size)

      col_names.each_with_index do |col_name, i|
        val = rs.read(DB::Any)

        if i == id_idx
          record[col_name] = val.nil? ? nil : val.to_s
        elsif fd = col_fds[i]
          record[col_name] = val.nil? ? nil : cast_from_db(val, fd.type)
        end
      end

      record
    end

    private def row_to_hash(rs : DB::ResultSet) : Hash(String, AnyData)
      map_row(rs, @fetch_col_names, @fetch_col_fds, 0)
    end

    private def cast_from_db(val : DB::Any, type : FieldType) : AnyData
      case type
      when .bool?
        case val
        when Int    then val != 0
        when Bool   then val
        when String then val == "true" || val == "1"
        else             false
        end
      when .int?
        case val
        when Int     then val.to_i64
        when Float64 then val.to_i64
        when String  then val.to_i64? || 0_i64
        else              0_i64
        end
      when .float?
        case val
        when Float64, Int then val.to_f64
        when String       then val.to_f64? || 0.0
        else                   0.0
        end
      when .time?
        case val
        when Time then val
          # Prevent unhandled 500s from corrupt or legacy dates in the database
        when String then Time::Format::RFC_3339.parse(val) rescue nil
        else             nil
        end
      when .str?
        val.to_s
      when .array?, .hash?
        val.is_a?(String) ? JsonHelper.from_string(val) : val.as?(AnyData) || val.to_s
      when .any?
        if val.is_a?(String) && (val.starts_with?('[') || val.starts_with?('{'))
          JsonHelper.from_string(val)
        else
          val.as?(AnyData) || val.to_s
        end
      else
        val.as?(AnyData) || val.to_s
      end
    end

    private def cast_to_db(val : AnyData) : DB::Any
      case val
      when Nil
        nil
      when Bool
        val ? 1 : 0
      when Time
        Time::Format::RFC_3339.format(val)
      when Array, Hash
        JsonHelper.to_string(val)
      else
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

    private def db_exists?(query : String, args : Array(DB::Any)) : Bool
      @db.query(query, args: args) { |rs| return true if rs.move_next }
      false
    end

    private def db_exists?(query : String, arg : DB::Any) : Bool
      @db.query(query, arg) { |rs| return true if rs.move_next }
      false
    end

    private def db_exists?(query : String, arg1 : DB::Any, arg2 : DB::Any) : Bool
      @db.query(query, arg1, arg2) { |rs| return true if rs.move_next }
      false
    end

    private def extract_db_col(field : String, dot_idx : Int32? = nil) : String
      dot = dot_idx || field.index('.')
      if dot
        "json_extract(#{field[0...dot]}, '$.#{field[dot + 1..]}')"
      else
        field
      end
    end

    # Zero-allocation version for when we are already writing to a String.build IO
    private def write_db_col(io : IO, field : String, dot_idx : Int32) : Nil
      slice = field.to_slice
      io << "json_extract("
      io.write_string(slice[0, dot_idx])
      io << ", '$."
      io.write_string(slice[dot_idx + 1, field.bytesize - dot_idx - 1])
      io << "')"
    end

    private def extract_value(rec : Hash(String, AnyData), field : String) : AnyData
      # Fast-path optimization: avoids the loop setup on the 99% of fields that don't have dots.
      # For fields that have, reusing `first_dot` index avoids a full O(n) scan.
      first_dot = field.index('.')
      return rec[field]? unless first_dot

      current : AnyData = rec
      start = 0
      dot : Int32? = first_dot

      loop do
        part = field[start...(dot || field.size)]
        return nil unless current.is_a?(Hash(String, AnyData))
        current = current[part]?
        break unless dot
        return nil if current.nil?
        start = dot + 1
        dot = field.index('.', start)
      end
      current
    end

    @[AlwaysInline]
    private def write_col_ref(io : IO, field : String, dot_idx : Int32?) : Nil
      if dot_idx
        write_db_col(io, field, dot_idx)
      else
        io << field
      end
    end

    # -------------------------------------------------------------------------
    # Uniqueness Constraints
    # -------------------------------------------------------------------------

    private def check_unique(record : Hash(String, AnyData), skip_id : String? = nil) : ServiceError?
      # 1. Single-field fast path (now natively includes nested hashes)
      @unique_fields.each_with_index do |(path, fd), i|
        val = extract_value(record, path)
        next if val.nil?

        duplicate = if skip_id
                      db_exists?(@unique_sqls_with_skip[i], cast_to_db(val), skip_id)
                    else
                      db_exists?(@unique_sqls_no_skip[i], cast_to_db(val))
                    end

        if duplicate
          return ServiceError.unprocessable("Unique constraint violation", {path => "already exists"} of String => AnyData)
        end
      end

      # 2. Compound unique constraints
      unless @unique_compound_indexes.empty?
        args = Array(DB::Any).new(initial_capacity: @max_compound_fields + 1)

        @unique_compound_indexes.each_with_index do |idx, i|
          args.clear
          missing_val = false

          idx.fields.each do |f|
            v = extract_value(record, f)
            if v.nil?
              # LCOV_EXCL_START - kcov wrongly reports this assignment as uncovered while reporting `break` as covered
              missing_val = true
              # LCOV_EXCL_STOP
              break
            end
            args << cast_to_db(v)
          end
          next if missing_val

          query = skip_id ? @compound_sqls_with_skip[i] : @compound_sqls_no_skip[i]
          args << skip_id.as(DB::Any) if skip_id

          if db_exists?(query, args)
            return ServiceError.unprocessable("Unique constraint violation", {@compound_key_names[i] => "already exists"} of String => AnyData)
          end
        end
      end

      nil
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
      if err = check_unique(ctx.data)
        return err
      end

      args = Array(DB::Any).new(initial_capacity: @columns_to_update.size)
      record = Hash(String, AnyData).new(initial_capacity: @columns_to_update.size + 1)

      @columns_to_update.each do |col|
        val = ctx.data[col]?
        args << cast_to_db(val)
        record[col] = val
      end

      result = @db.exec(@insert_sql, args: args)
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
      filters = q.typed_filters(@sch)
      return filters if filters.is_a?(ServiceError)

      # Increased heuristic to accommodate typical $in conditions safely
      args = Array(DB::Any).new(initial_capacity: filters.size * 8)

      col_names = @fetch_col_names
      col_fds = @fetch_col_fds
      id_idx = 0

      # Increased capacity to 512 to prevent buffer doubling on medium-to-large queries
      query = String.build(capacity: 512) do |sql|
        sql << "SELECT "

        if fields = q.select
          built_names = Array(String).new(initial_capacity: fields.size + 1)
          built_fds = Array(FieldDescriptor?).new(initial_capacity: fields.size + 1)
          has_id = false

          fields.each do |c|
            if c == "id"
              next if has_id
              has_id = true
              id_idx = built_names.size
              sql << ", " if built_names.size > 0
              built_names << "id"
              built_fds << nil
              sql << "id"
            elsif @columns_to_update.includes?(c)
              fd = @sch.find_field(c)
              sql << ", " if built_names.size > 0
              built_names << c
              built_fds << fd
              sql << c
            else
              return ServiceError.bad_request("Invalid select field: #{c}")
            end
          end

          # Contract: Adapters must always fetch the ID so records can be uniquely identified
          unless has_id
            id_idx = built_names.size
            sql << ", " if built_names.size > 0
            built_names << "id"
            built_fds << nil
            sql << "id"
          end

          col_names = built_names
          col_fds = built_fds
        else
          sql << @select_all_sql
        end

        sql << " FROM " << @table_name

        first_where = true
        filters.each do |field, conditions|
          next if conditions.empty?
          fd = conditions.first.fd

          # Strictly prevent silently dropping filters for unknown fields
          return ServiceError.bad_request("Unknown query field: #{field}") unless fd

          dot_idx = field.index('.')
          is_array = fd.type.array?

          conditions.each do |cond|
            sql << (first_where ? " WHERE " : " AND ")
            first_where = false

            if cond.op.in? || cond.op.nin?
              op_sql = cond.op.in? ? "IN" : "NOT IN"
              arr = cond.value.as(Array(AnyData))
              write_col_ref(sql, field, dot_idx)
              sql << " " << op_sql << " ("
              arr.each_with_index do |v, i|
                sql << ", " if i > 0
                sql << "?"
                args << cast_to_db(v)
              end
              sql << ")"
            elsif is_array && cond.op.eq?
              sql << "EXISTS (SELECT 1 FROM json_each("
              write_col_ref(sql, field, dot_idx)
              sql << ") WHERE value = ?)"
              args << cast_to_db(cond.value)
            elsif is_array && cond.op.ne?
              sql << "NOT EXISTS (SELECT 1 FROM json_each("
              write_col_ref(sql, field, dot_idx)
              sql << ") WHERE value = ?)"
              args << cast_to_db(cond.value)
            else
              op_sql = case cond.op
                       when .eq?  then "="
                       when .ne?  then "!="
                       when .gt?  then ">"
                       when .gte? then ">="
                       when .lt?  then "<"
                       when .lte? then "<="
                       else            "="
                       end
              write_col_ref(sql, field, dot_idx)
              sql << " " << op_sql << " ?"
              args << cast_to_db(cond.value)
            end
          end
        end

        if sort = q.sort
          first_sort = true
          sort.each do |(f, dir)|
            dot_idx = f.index('.')
            valid_col = dot_idx ? !@sch.find_field(f).nil? : (f == "id" || @columns_to_update.includes?(f))

            return ServiceError.bad_request("Unknown sort field: #{f}") unless valid_col

            sql << (first_sort ? " ORDER BY " : ", ")
            if dot_idx
              write_db_col(sql, f, dot_idx)
            else
              sql << f
            end
            sql << (dir == 1 ? " ASC" : " DESC")
            first_sort = false
          end
        end

        if limit = q.limit
          sql << " LIMIT " << limit
        elsif q.skip
          sql << " LIMIT -1"
        end

        if skip = q.skip
          sql << " OFFSET " << skip
        end
      end

      results = Array(Hash(String, AnyData)).new(initial_capacity: q.limit || 16)

      @db.query(query, args: args) do |rs|
        rs.each do
          results << map_row(rs, col_names, col_fds, id_idx)
        end
      end

      results
    end

    def update(ctx : RuleContext) : Hash(String, AnyData) | ServiceError
      id = ctx.id
      return ServiceError.bad_request("ID required for update") unless id

      if err = check_unique(ctx.data, skip_id: id)
        return err
      end

      args = Array(DB::Any).new(initial_capacity: @columns_to_update.size + 1)
      record = Hash(String, AnyData).new(initial_capacity: @columns_to_update.size + 1)
      record["id"] = id.as(AnyData)

      @columns_to_update.each do |col|
        val = ctx.data[col]?
        args << cast_to_db(val)
        record[col] = val
      end
      args << id

      result = @db.exec(@update_sql, args: args)
      return ServiceError.not_found if result.rows_affected == 0

      record
    end

    def patch(ctx : RuleContext) : Hash(String, AnyData) | ServiceError
      id = ctx.id
      return ServiceError.bad_request("ID required for patch") unless id

      existing = fetch_by_id(id)
      return ServiceError.not_found unless existing

      columns = Array(String).new(initial_capacity: ctx.data.size)
      ctx.data.each do |k, v|
        next if k == "id"
        # Validate solely against top-level columns without triggering dot-notation scans
        return ServiceError.bad_request("Unknown column: #{k}") unless @columns_to_update.includes?(k)

        existing[k] = v
        columns << k
      end

      return existing if columns.empty?

      if err = check_unique(existing, skip_id: id)
        return err
      end

      args = Array(DB::Any).new(initial_capacity: columns.size + 1)

      # If the column count matches, we can safely reuse the pre-compiled full UPDATE statement
      # because we already verified all columns exist in @columns_to_update
      if columns.size == @columns_to_update.size
        query = @update_sql
        @columns_to_update.each { |c| args << cast_to_db(existing[c]) }
      else
        query = String.build(capacity: 128) do |sql|
          sql << "UPDATE " << @table_name << " SET "
          columns.each_with_index do |col, i|
            sql << ", " if i > 0
            sql << col << " = ?"
            args << cast_to_db(existing[col])
          end
          sql << " WHERE id = ?"
        end
      end

      args << id

      result = @db.exec(query, args: args)
      return ServiceError.new("Record modified concurrently", 409) if result.rows_affected == 0

      existing
    end
  end
end
