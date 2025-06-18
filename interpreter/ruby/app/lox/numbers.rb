# frozen_string_literal: true

module Lox
  # Lox has one number type, a double, printed three different ways depending on where it shows up.
  # These match the reference implementation the CodeCrafters tests compare against.
  module Numbers
    module_function

    # For tokens and syntax trees: six decimals, trailing zeros trimmed, always a decimal point. 42 is 42.0.
    def literal(value)
      # Rounded from the exact binary value (ties to even), like C's %.6f. Ruby's own format("%.6f")
      # can round the wrong way here (it gives 1.000000 for 1.0000005, which is stored a bit above).
      micros = (value.to_r * 1_000_000).round(half: :even)
      whole, frac = micros.abs.divmod(1_000_000)
      trimmed = format("%s%d.%06d", micros.negative? ? "-" : "", whole, frac).sub(/0+\z/, "")
      trimmed.end_with?(".") ? "#{trimmed}0" : trimmed
    end

    # For print: the shortest round-trip digits, never in exponent form. 42 is 42.
    def plain(value)
      special = special(value)
      return special if special

      digits, exp = shortest(value)
      sign = value.negative? ? "-" : ""
      if exp.negative?
        "#{sign}0.#{'0' * (-exp - 1)}#{digits}"
      elsif digits.length <= exp + 1
        "#{sign}#{digits}#{'0' * (exp + 1 - digits.length)}"
      else
        "#{sign}#{digits[0..exp]}.#{digits[(exp + 1)..]}"
      end
    end

    # For the result of evaluate (Go's %v): exponent form from a million up and below 0.0001, as in 1e+06.
    def compact(value)
      special = special(value)
      return special if special

      digits, exp = shortest(value)
      return plain(value) if exp >= -4 && exp < 6

      mantissa = digits.length == 1 ? digits : "#{digits[0]}.#{digits[1..]}"
      format("%s%se%s%02d", value.negative? ? "-" : "", mantissa, exp.negative? ? "-" : "+", exp.abs)
    end

    def special(value)
      return "NaN" if value.nan?
      return value.positive? ? "+Inf" : "-Inf" if value.infinite?
      return (1.0 / value).negative? ? "-0" : "0" if value.zero?

      nil
    end

    # The shortest digits that read back as the same double (Float#to_s gives them), and the
    # decimal exponent of the first digit: 1234.5 is ["12345", 3].
    def shortest(value)
      mantissa, exponent = value.abs.to_s.split("e")
      whole, fraction = mantissa.split(".")
      fraction ||= ""
      exp = exponent.to_i
      exp += if whole.delete("0").empty?
               -(fraction.length - fraction.sub(/\A0+/, "").length) - 1
             else
               whole.length - 1
             end
      digits = (whole + fraction).sub(/\A0+/, "").sub(/0+\z/, "")
      [digits.empty? ? "0" : digits, exp]
    end
  end
end
