# frozen_string_literal: true

require_relative "errors"

# Strict number parsing and formatting, matching the Java reference
# (Long.parseLong, Double.parseDouble, Double.toString and String.format).
module Numbers
  LONG_MAX = (1 << 63) - 1
  LONG_MIN = -(1 << 63)
  INT_MAX = (1 << 31) - 1
  INT_MIN = -(1 << 31)

  INTEGER = /\A[+-]?[0-9]+\z/
  DOUBLE = /\A[\x00-\x20]*[+-]?(?:NaN|Infinity|(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?[fFdD]?)[\x00-\x20]*\z/
  DECIMAL = /\A([0-9]*)(?:\.([0-9]*))?(?:[eE]([+-]?[0-9]+))?\z/

  module_function

  # A signed 64-bit integer, or NotAnInteger.
  def parse_long(text)
    raise NotAnInteger, "not an integer" unless text.is_a?(String) && INTEGER.match?(text)

    value = text.to_i
    raise NotAnInteger, "out of range" if value < LONG_MIN || value > LONG_MAX

    value
  end

  # A signed 32-bit integer, or NotAnInteger.
  def parse_int(text)
    value = parse_long(text)
    raise NotAnInteger, "out of range" if value < INT_MIN || value > INT_MAX

    value
  end

  # Like Java's Double.parseDouble (minus hex floats), or NotAFloat.
  def parse_double(text)
    raise NotAFloat, "not a float" unless text.is_a?(String) && DOUBLE.match?(text)

    body = text.sub(/\A[\x00-\x20]+/, "").sub(/[\x00-\x20]+\z/, "").sub(/[fFdD]\z/, "")
    negative = false
    if body.start_with?("+", "-")
      negative = body.start_with?("-")
      body = body.byteslice(1, body.bytesize - 1)
    end
    return Float::NAN if body == "NaN"
    return negative ? -Float::INFINITY : Float::INFINITY if body == "Infinity"

    match = DECIMAL.match(body)
    raise NotAFloat, "not a float" if match.nil?

    whole = match[1].empty? ? "0" : match[1]
    fraction = match[2].nil? || match[2].empty? ? "0" : match[2]
    exponent = match[3] || "0"
    value = Float("#{whole}.#{fraction}e#{exponent}")
    negative ? -value : value
  rescue ArgumentError
    raise NotAFloat, "not a float"
  end

  # Java's (long) cast of a double: truncates, NaN becomes 0, and it saturates.
  def to_long(value)
    return 0 if value.nan?
    return LONG_MAX if value >= LONG_MAX
    return LONG_MIN if value <= LONG_MIN

    value.to_i
  end

  # Prints a double the way Redis does: no exponent, no trailing ".0", and just
  # enough digits to read back the same number.
  def format_number(value)
    return "nan" if value.nan?
    return value.positive? ? "inf" : "-inf" if value.infinite?
    return value.to_i.to_s if value == value.floor && value.abs < 1e17

    negative, digits, point = decompose(value)
    body =
      if point <= 0
        "0.#{'0' * -point}#{digits}"
      elsif point >= digits.length
        digits + ("0" * (point - digits.length))
      else
        "#{digits[0, point]}.#{digits[point..]}"
      end
    negative ? "-#{body}" : body
  end

  # Java's String.format("%.Nf"): the shortest decimal form, rounded half-up.
  def format_fixed(value, places)
    return "NaN" if value.nan?
    return value.positive? ? "Infinity" : "-Infinity" if value.infinite?

    negative, digits, point = decompose(value)
    keep = point + places
    kept = keep.positive? ? digits[0, keep].ljust(keep, "0") : ""
    next_digit = keep >= 0 ? digits[keep] : nil
    units = (kept.empty? ? 0 : kept.to_i) + (next_digit && next_digit >= "5" ? 1 : 0)
    text = units.to_s.rjust(places + 1, "0")
    body = places.positive? ? "#{text[0...-places]}.#{text[-places..]}" : text
    negative ? "-#{body}" : body
  end

  # Splits a finite double into [negative?, significant digits, decimal point position],
  # so that the value is 0.<digits> * 10**point. Uses the shortest round-trip digits.
  def decompose(value)
    text = value.to_s # e.g. "20.5", "1.0e-05", "3.663832614298053e+15"
    negative = text.start_with?("-")
    text = text[1..] if negative
    mantissa, exponent = text.split("e")
    whole, fraction = mantissa.split(".")
    digits = whole + (fraction || "")
    point = whole.length + exponent.to_i

    unpadded = digits.sub(/\A0+/, "")
    point -= digits.length - unpadded.length
    digits = unpadded.sub(/0+\z/, "")
    return [negative, "0", 1] if digits.empty?

    [negative, digits, point]
  end
end
