# frozen_string_literal: true

# Comparing and printing column values (nil, Integer, Float, text or blob).
module Values
  def self.blob?(value) = value.is_a?(String) && value.encoding == Encoding::BINARY

  # SQLite's sort order: NULL, then numbers, then text, then blobs. Text
  # compares byte by byte, which is the default BINARY collation, and is
  # what String#<=> does.
  def self.compare(a, b)
    class_a = sort_class(a)
    class_b = sort_class(b)
    return class_a <=> class_b if class_a != class_b

    case a
    when nil then 0
    when Integer then b.is_a?(Integer) ? a <=> b : a.to_f <=> b.to_f
    when Float then a <=> b.to_f
    else a <=> b
    end
  end

  def self.sort_class(value)
    case value
    when nil then 0
    when Numeric then 1
    when String then blob?(value) ? 3 : 2
    else raise ArgumentError, "can't compare #{value.inspect}"
    end
  end
  private_class_method :sort_class

  # SQLite's comparison rules: before comparing, a column with INTEGER, REAL
  # or NUMERIC affinity turns the other side into a number if it can, and
  # a TEXT column turns a side with no affinity of its own (a literal) into
  # text. affinity is a column's affinity, or nil for anything that isn't a column.
  # https://www.sqlite.org/datatype3.html#type_conversions_prior_to_comparison
  def self.apply_comparison_affinity(a, affinity_a, b, affinity_b)
    if numeric_affinity?(affinity_a) || numeric_affinity?(affinity_b)
      a = to_numeric(a) unless numeric_affinity?(affinity_a)
      b = to_numeric(b) unless numeric_affinity?(affinity_b)
    elsif affinity_a.nil?
      a = coerce(a, affinity_b)
    elsif affinity_b.nil?
      b = coerce(b, affinity_a)
    end
    [a, b]
  end

  # What comparing with a column of this affinity turns a value with no affinity into.
  def self.coerce(value, affinity)
    case affinity
    when :integer, :real, :numeric then to_numeric(value)
    when :text then value.is_a?(Numeric) ? format(value) : value
    else value
    end
  end

  def self.numeric_affinity?(affinity) = %i[integer real numeric].include?(affinity)
  private_class_method :numeric_affinity?

  # Text that spells out a number becomes that number. Anything else stays as it is.
  def self.to_numeric(value)
    return value unless value.is_a?(String) && !blob?(value)

    as_number(value) || value
  end
  private_class_method :to_numeric

  INTEGER_RANGE = (-(1 << 63)...(1 << 63)).freeze
  private_constant :INTEGER_RANGE

  # The number some text spells out, or nil if it isn't one. Spaces around it
  # are fine; hex, underscores, Infinity and the like aren't numbers in SQL.
  def self.as_number(text)
    text = text.strip
    if text.match?(/\A[+-]?\d+\z/)
      value = Integer(text, 10)
      return INTEGER_RANGE.cover?(value) ? value : value.to_f # too big for an integer, so a real
    end
    return nil unless text.match?(/\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/)

    # Float() wants a digit on both sides of the point, and SQL doesn't.
    Float(text.sub(/\A([+-]?)\./, '\10.').sub(/\.(?=[eE]|\z)/, ".0"))
  end

  # Formats a value the way the sqlite3 shell prints it: NULL as nothing at all.
  def self.format(value)
    case value
    when nil then ""
    when Float then format_real(value)
    when String then blob?(value) ? value.dup.force_encoding(Encoding::UTF_8) : value
    else value.to_s
    end
  end

  # SQLite prints reals with its own "%!.15g": 15 significant digits, like
  # C's %.15g, except that there's always a point, so 1e20 is "1.0e+20".
  def self.format_real(d)
    return d.positive? ? "Inf" : "-Inf" if d.infinite?

    mantissa, exponent = Kernel.format("%.15g", d).split("e")
    mantissa += ".0" unless mantissa.include?(".")
    exponent ? "#{mantissa}e#{exponent}" : mantissa
  end
  private_class_method :format_real
end
