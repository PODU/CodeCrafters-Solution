defmodule Values do
  @moduledoc """
  Comparing and printing column values: nil, integers, floats (or
  `:infinity` and `:neg_infinity`), text binaries and `{:blob, bytes}`.
  """

  @min_integer -0x8000000000000000
  @max_integer 0x7FFFFFFFFFFFFFFF

  @doc """
  SQLite's sort order: NULL, then numbers, then text, then blobs. Text
  compares byte by byte as UTF-8, which is the default BINARY collation.
  Returns `:lt`, `:eq` or `:gt`.
  """
  def compare(a, b) do
    case {sort_class(a), sort_class(b)} do
      {same, same} -> compare_same(a, b)
      {class_a, class_b} -> order(class_a, class_b)
    end
  end

  defp compare_same(nil, nil), do: :eq
  defp compare_same({:blob, a}, {:blob, b}), do: order(a, b)
  defp compare_same(a, b) when is_binary(a), do: order(a, b)
  defp compare_same(a, b), do: order(numeric_order(a), numeric_order(b))

  defp sort_class(nil), do: 0
  defp sort_class(text) when is_binary(text), do: 2
  defp sort_class({:blob, _}), do: 3
  defp sort_class(_number), do: 1

  # Puts the infinities on either side of every finite number.
  defp numeric_order(:neg_infinity), do: {0, 0}
  defp numeric_order(:infinity), do: {2, 0}
  defp numeric_order(number), do: {1, number}

  defp order(a, b) do
    cond do
      a < b -> :lt
      a > b -> :gt
      true -> :eq
    end
  end

  @doc """
  Comparison for WHERE. Like SQLite comparing a text column with a number,
  text that looks like a number is compared as one.
  """
  def compare_loosely(a, b) do
    cond do
      number?(a) and is_binary(b) -> compare(a, parse_number(b) || b)
      is_binary(a) and number?(b) -> compare(parse_number(a) || a, b)
      true -> compare(a, b)
    end
  end

  def number?(value), do: is_number(value) or value in [:infinity, :neg_infinity]

  @doc """
  Reads text as a 64-bit integer if it is one, or else as a float, the way
  Java's Long.parseLong and Double.parseDouble do. Returns nil for anything else.
  """
  def parse_number(text) do
    text = String.trim(text)

    case Integer.parse(text) do
      {integer, ""} when integer in @min_integer..@max_integer -> integer
      _ -> parse_float(text)
    end
  end

  defp parse_float(text) do
    case Regex.run(~r/\A([+-]?)(\d*)(?:\.(\d*))?(?:[eE]([+-]?\d+))?[fFdD]?\z/, text) do
      [_ | parts] ->
        [sign, whole, fraction, exponent] = parts ++ List.duplicate("", 4 - length(parts))

        if whole == "" and fraction == "" do
          nil
        else
          String.to_float("#{sign}#{zero(whole)}.#{zero(fraction)}e#{zero(exponent)}")
        end

      nil ->
        nil
    end
  rescue
    # An exponent too big for a float.
    ArgumentError -> nil
  end

  defp zero(""), do: "0"
  defp zero(digits), do: digits

  @doc "Formats a value the way the sqlite3 shell prints it: NULL as nothing at all."
  def format(nil), do: ""
  def format(:infinity), do: "Inf"
  def format(:neg_infinity), do: "-Inf"
  def format({:blob, bytes}), do: String.replace_invalid(bytes)
  def format(integer) when is_integer(integer), do: Integer.to_string(integer)
  def format(real) when is_float(real), do: format_real(real)
  def format(text) when is_binary(text), do: text

  # Like SQLite's "%!.15g": 15 significant digits, in plain notation unless
  # the exponent is below -4 or above 14, and always with a digit after the
  # point, as in 371.0 or 1.0e+20.
  defp format_real(real) when real == 0, do: "0.0"

  defp format_real(real) do
    {digits, point_at} = decimal_digits(abs(real))
    sign = if real < 0, do: "-", else: ""
    # The power of ten of the first digit.
    sign <> layout(digits, point_at - 1)
  end

  defp layout(<<first::binary-size(1), rest::binary>>, exponent)
       when exponent < -4 or exponent >= 15 do
    exponent_sign = if exponent >= 0, do: "+", else: "-"
    power = exponent |> abs() |> Integer.to_string() |> String.pad_leading(2, "0")
    first <> "." <> or_zero(rest) <> "e" <> exponent_sign <> power
  end

  defp layout(digits, exponent) when exponent >= 0 do
    {whole, fraction} = digits |> String.pad_trailing(exponent + 1, "0") |> String.split_at(exponent + 1)
    whole <> "." <> or_zero(fraction)
  end

  defp layout(digits, exponent), do: "0." <> String.duplicate("0", -exponent - 1) <> digits

  defp or_zero(""), do: "0"
  defp or_zero(digits), do: digits

  # The first 15 significant digits of a positive number, rounded, without
  # trailing zeros, and how many digits come before the decimal point.
  #
  # This follows sqlite3FpDecode in SQLite's util.c step for step, rather
  # than rounding exactly, because SQLite's own result sometimes differs in
  # the last digit. It scales the number into 18 or 19 digits using
  # double-double arithmetic, then rounds half up at the 15th.
  defp decimal_digits(real) do
    {hi, lo, power} = scale(real)
    whole = if lo < 0, do: trunc(hi) - trunc(-lo), else: trunc(hi) + trunc(lo)
    raw = Integer.to_string(whole)

    {rounded, point_at} =
      if byte_size(raw) > 15 do
        round_up = if :binary.at(raw, 15) >= ?5, do: 1, else: 0
        shown = Integer.to_string(String.to_integer(binary_part(raw, 0, 15)) + round_up)
        {shown, byte_size(raw) + power + byte_size(shown) - 15}
      else
        {raw, byte_size(raw) + power}
      end

    {String.trim_trailing(rounded, "0"), point_at}
  end

  # Multiplies by powers of ten until the number is between about 9.2e17 and
  # 9.2e18. The result is hi + lo times 10^power.
  defp scale(real) when real > 9.223372036854774784e18 do
    {real, 0.0, 0}
    |> scale_while(&(&1 > 9.223372036854774784e118), 100, 1.0e-100, -1.99918998026028836196e-117)
    |> scale_while(&(&1 > 9.223372036854774784e28), 10, 1.0e-10, -3.6432197315497741579e-27)
    |> scale_while(&(&1 > 9.223372036854774784e18), 1, 1.0e-1, -5.5511151231257827021e-18)
  end

  defp scale(real) do
    {real, 0.0, 0}
    |> scale_while(&(&1 < 9.223372036854774784e-83), -100, 1.0e100, -1.5902891109759918046e83)
    |> scale_while(&(&1 < 9.223372036854774784e7), -10, 1.0e10, 0.0)
    |> scale_while(&(&1 < 9.22337203685477478e17), -1, 1.0e1, 0.0)
  end

  defp scale_while({hi, lo, power}, test, step, y, yy) do
    if test.(hi) do
      {hi, lo} = dekker_multiply(hi, lo, y, yy)
      scale_while({hi, lo, power + step}, test, step, y, yy)
    else
      {hi, lo, power}
    end
  end

  # Multiplies the double-double (x, xx) by (y, yy), keeping about 106 bits.
  defp dekker_multiply(x, xx, y, yy) do
    hx = split(x)
    tx = x - hx
    hy = split(y)
    ty = y - hy
    p = hx * hy
    q = hx * ty + tx * hy
    c = p + q
    cc = p - c + q + tx * ty
    cc = x * yy + xx * y + cc
    hi = c + cc
    {hi, c - hi + cc}
  end

  # The top 26 bits of the mantissa, so that two halves multiply exactly.
  defp split(value) do
    <<bits::64>> = <<value::float>>
    <<high::float>> = <<Bitwise.band(bits, 0xFFFFFFFFFC000000)::64>>
    high
  end
end
