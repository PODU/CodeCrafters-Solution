defmodule Lox.Numbers do
  @moduledoc """
  Lox numbers are IEEE doubles. BEAM floats can't hold infinities or NaN (an
  operation that would produce one raises instead), so those three values are
  the atoms `:inf`, `:neg_inf` and `:nan`, and every arithmetic operation and
  comparison here handles them the way IEEE 754 does. Negative zero is a real
  float (-0.0); its sign is always read from the bit pattern.

  Numbers print three different ways, matching the reference implementation:

    * `literal/1` for tokens and syntax trees: six decimals, correctly rounded
      from the exact binary value, trailing zeros trimmed (42 is "42.0").
    * `plain/1` for print: shortest round-trip digits, never an exponent.
    * `compact/1` for the evaluate command (Go's %v): exponent form when the
      decimal exponent is below -4 or at least 6, as in "1e+06".
  """

  @specials [:inf, :neg_inf, :nan]
  @infinities [:inf, :neg_inf]

  defguard is_lox_number(value) when is_float(value) or value in [:inf, :neg_inf, :nan]

  @doc "Parses a number lexeme (digits, optionally with a fraction) to a float."
  def parse(lexeme) do
    case Float.parse(lexeme) do
      {value, ""} -> value
      _ -> :inf
    end
  rescue
    # Only a literal too big for a double gets here.
    _ in [ArgumentError, ArithmeticError] -> :inf
  end

  def neg(:inf), do: :neg_inf
  def neg(:neg_inf), do: :inf
  def neg(:nan), do: :nan

  def neg(value) when is_float(value) do
    <<sign::1, rest::bitstring>> = <<value::float>>
    <<negated::float>> = <<(1 - sign)::1, rest::bitstring>>
    negated
  end

  def add(:nan, _), do: :nan
  def add(_, :nan), do: :nan
  def add(:inf, :neg_inf), do: :nan
  def add(:neg_inf, :inf), do: :nan
  def add(a, _) when a in @infinities, do: a
  def add(_, b) when b in @infinities, do: b

  def add(a, b) do
    a + b
  rescue
    # Overflow: both operands have the same sign.
    ArithmeticError -> infinity(sign(a))
  end

  def sub(a, b), do: add(a, neg(b))

  def mul(:nan, _), do: :nan
  def mul(_, :nan), do: :nan

  def mul(a, b) when a in @infinities or b in @infinities do
    if zero?(a) or zero?(b), do: :nan, else: infinity(sign(a) * sign(b))
  end

  def mul(a, b) do
    a * b
  rescue
    ArithmeticError -> infinity(sign(a) * sign(b))
  end

  def divide(:nan, _), do: :nan
  def divide(_, :nan), do: :nan
  def divide(a, b) when a in @infinities and b in @infinities, do: :nan
  def divide(a, b) when a in @infinities, do: infinity(sign(a) * sign(b))
  def divide(a, b) when b in @infinities, do: signed_zero(sign(a) * sign(b))

  def divide(a, b) do
    cond do
      b == 0.0 and a == 0.0 -> :nan
      b == 0.0 -> infinity(sign(a) * sign(b))
      true -> checked_divide(a, b)
    end
  end

  defp checked_divide(a, b) do
    a / b
  rescue
    ArithmeticError -> infinity(sign(a) * sign(b))
  end

  @doc "op is :lt, :le, :gt or :ge. Any comparison with NaN is false."
  def compare(_op, :nan, _), do: false
  def compare(_op, _, :nan), do: false

  def compare(op, a, b) do
    x = order_key(a)
    y = order_key(b)

    case op do
      :lt -> x < y
      :le -> x <= y
      :gt -> x > y
      :ge -> x >= y
    end
  end

  # Adding 0.0 turns -0.0 into 0.0, so the two zeros compare equal.
  defp order_key(:neg_inf), do: {0, 0.0}
  defp order_key(:inf), do: {2, 0.0}
  defp order_key(value), do: {1, value + 0.0}

  @doc "IEEE equality: -0 == 0, NaN equals nothing."
  def equal?(:nan, _), do: false
  def equal?(_, :nan), do: false
  def equal?(a, b) when is_float(a) and is_float(b), do: a == b
  def equal?(a, b), do: a === b

  defp sign(:inf), do: 1
  defp sign(:neg_inf), do: -1
  defp sign(value) when is_float(value), do: if(sign_bit(value) == 1, do: -1, else: 1)

  defp sign_bit(value) do
    <<bit::1, _::bitstring>> = <<value::float>>
    bit
  end

  defp zero?(value), do: is_float(value) and value == 0.0

  defp infinity(sign) when sign > 0, do: :inf
  defp infinity(_sign), do: :neg_inf

  defp signed_zero(sign) when sign > 0, do: 0.0
  defp signed_zero(_sign), do: neg(0.0)

  @doc "Six decimals, trailing zeros trimmed but at least one left: 42 is 42.0."
  def literal(value) when is_float(value) do
    <<sign::1, exponent::11, fraction::52>> = <<value::float>>

    {mantissa, power} =
      if exponent == 0,
        do: {fraction, -1074},
        else: {fraction + Integer.pow(2, 52), exponent - 1075}

    scaled = scale_round(mantissa, power)
    whole = Integer.to_string(div(scaled, 1_000_000))

    decimals =
      rem(scaled, 1_000_000)
      |> Integer.to_string()
      |> String.pad_leading(6, "0")
      |> String.trim_trailing("0")

    decimals = if decimals == "", do: "0", else: decimals
    if(sign == 1, do: "-", else: "") <> whole <> "." <> decimals
  end

  def literal(value) when value in @specials, do: plain(value)

  # mantissa * 2^power * 10^6, rounded half to even, using exact integers.
  defp scale_round(mantissa, power) when power >= 0,
    do: mantissa * Integer.pow(2, power) * 1_000_000

  defp scale_round(mantissa, power) do
    numerator = mantissa * 1_000_000
    denominator = Integer.pow(2, -power)
    quotient = div(numerator, denominator)
    twice_remainder = 2 * rem(numerator, denominator)

    cond do
      twice_remainder > denominator -> quotient + 1
      twice_remainder < denominator -> quotient
      rem(quotient, 2) == 1 -> quotient + 1
      true -> quotient
    end
  end

  @doc "For print: shortest round-trip digits, never in exponent form: 42 is 42."
  def plain(:nan), do: "NaN"
  def plain(:inf), do: "+Inf"
  def plain(:neg_inf), do: "-Inf"

  def plain(value) when is_float(value) and value == 0.0,
    do: if(sign_bit(value) == 1, do: "-0", else: "0")

  def plain(value) when is_float(value) do
    {digits, exponent} = shortest(value)
    count = byte_size(digits)

    body =
      cond do
        exponent < 0 ->
          "0." <> String.duplicate("0", -exponent - 1) <> digits

        count <= exponent + 1 ->
          digits <> String.duplicate("0", exponent + 1 - count)

        true ->
          binary_part(digits, 0, exponent + 1) <> "." <>
            binary_part(digits, exponent + 1, count - exponent - 1)
      end

    sign_prefix(value) <> body
  end

  @doc "For the evaluate command (Go's %v): 1000000 is 1e+06, 0.00001 is 1e-05."
  def compact(value) when value in @specials, do: plain(value)
  def compact(value) when is_float(value) and value == 0.0, do: plain(value)

  def compact(value) when is_float(value) do
    {digits, exponent} = shortest(value)

    if exponent >= -4 and exponent < 6 do
      plain(value)
    else
      mantissa =
        if byte_size(digits) == 1,
          do: digits,
          else: binary_part(digits, 0, 1) <> "." <> binary_part(digits, 1, byte_size(digits) - 1)

      exponent_sign = if exponent < 0, do: "-", else: "+"
      power = exponent |> abs() |> Integer.to_string() |> String.pad_leading(2, "0")
      sign_prefix(value) <> mantissa <> "e" <> exponent_sign <> power
    end
  end

  defp sign_prefix(value), do: if(value < 0, do: "-", else: "")

  # The shortest digits that read back as the same double (no leading or
  # trailing zeros), and the decimal exponent of the first digit.
  # The value must be finite and non-zero.
  defp shortest(value) do
    text = :erlang.float_to_binary(abs(value), [:short])

    {mantissa, exponent} =
      case String.split(text, ["e", "E"]) do
        [m] -> {m, 0}
        [m, e] -> {m, e |> String.trim_leading("+") |> String.to_integer()}
      end

    {whole, fraction} =
      case String.split(mantissa, ".") do
        [w] -> {w, ""}
        [w, f] -> {w, f}
      end

    first_digit_exponent =
      if String.trim_leading(whole, "0") == "" do
        leading_zeros = byte_size(fraction) - byte_size(String.trim_leading(fraction, "0"))
        exponent - leading_zeros - 1
      else
        exponent + byte_size(whole) - 1
      end

    digits =
      case (whole <> fraction) |> String.trim_leading("0") |> String.trim_trailing("0") do
        "" -> "0"
        d -> d
      end

    {digits, first_digit_exponent}
  end
end
