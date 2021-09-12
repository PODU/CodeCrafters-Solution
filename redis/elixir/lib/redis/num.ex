defmodule Redis.Num do
  @moduledoc """
  Number parsing and printing that behaves like the Java reference
  (Long.parseLong, Double.parseDouble and Redis-style double formatting).
  """

  @long_min -9_223_372_036_854_775_808
  @long_max 9_223_372_036_854_775_807
  @int_min -2_147_483_648
  @int_max 2_147_483_647

  def long_max, do: @long_max

  @doc "Optional sign then digits, within the signed 64-bit range."
  def parse_long(text), do: parse_ranged(text, @long_min, @long_max)

  def parse_long!(text) do
    case parse_long(text) do
      {:ok, n} -> n
      :error -> raise Redis.NotInteger
    end
  end

  def parse_int!(text) do
    case parse_ranged(text, @int_min, @int_max) do
      {:ok, n} -> n
      :error -> raise Redis.NotInteger
    end
  end

  defp parse_ranged(text, min, max) do
    case parse_integer(text) do
      {:ok, n} when n >= min and n <= max -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_integer(<<?-, digits::binary>>) do
    if digits?(digits), do: {:ok, -String.to_integer(digits)}, else: :error
  end

  defp parse_integer(<<?+, digits::binary>>) do
    if digits?(digits), do: {:ok, String.to_integer(digits)}, else: :error
  end

  defp parse_integer(digits) do
    if digits?(digits), do: {:ok, String.to_integer(digits)}, else: :error
  end

  defp digits?(<<>>), do: false
  defp digits?(text), do: all_digits?(text)

  defp all_digits?(<<>>), do: true
  defp all_digits?(<<c, rest::binary>>) when c >= ?0 and c <= ?9, do: all_digits?(rest)
  defp all_digits?(_), do: false

  @doc """
  Like Double.parseDouble. Returns `{:ok, float}`, `{:ok, :inf}`, `{:ok, :neg_inf}`,
  `{:ok, :nan}` or `:error`.
  """
  def parse_double(text) do
    {negative, body} =
      case trim(text) do
        "-" <> rest -> {true, rest}
        "+" <> rest -> {false, rest}
        other -> {false, other}
      end

    case body do
      "Infinity" -> {:ok, if(negative, do: :neg_inf, else: :inf)}
      "NaN" -> {:ok, :nan}
      _ -> parse_decimal(strip_suffix(body), negative)
    end
  end

  # digits [. digits] [(e|E) [+-] digits], with at least one digit before the exponent.
  defp parse_decimal(body, negative) do
    {int, rest} = take_digits(body)

    {frac, rest} =
      case rest do
        "." <> after_point -> take_digits(after_point)
        _ -> {"", rest}
      end

    exponent =
      case rest do
        "" -> {:ok, 0}
        <<e, exp::binary>> when e in [?e, ?E] -> parse_exponent(exp)
        _ -> :error
      end

    case exponent do
      {:ok, exp} when int != "" or frac != "" -> to_float(int, frac, exp, negative)
      _ -> :error
    end
  end

  defp parse_exponent("+" <> digits), do: exponent_digits(digits, 1)
  defp parse_exponent("-" <> digits), do: exponent_digits(digits, -1)
  defp parse_exponent(digits), do: exponent_digits(digits, 1)

  defp exponent_digits(digits, sign) do
    if digits?(digits), do: {:ok, sign * String.to_integer(digits)}, else: :error
  end

  defp take_digits(text), do: take_digits(text, 0)

  defp take_digits(text, n) do
    case text do
      <<_::binary-size(n), c, _::binary>> when c >= ?0 and c <= ?9 -> take_digits(text, n + 1)
      _ -> {binary_part(text, 0, n), binary_part(text, n, byte_size(text) - n)}
    end
  end

  defp to_float(int, frac, exponent, negative) do
    text =
      (if(negative, do: "-", else: "") <>
         if(int == "", do: "0", else: int) <>
         "." <> if(frac == "", do: "0", else: frac)) <> "e" <> Integer.to_string(exponent)

    {:ok, :erlang.binary_to_float(text)}
  rescue
    ArgumentError ->
      # Out of the double range: Java rounds to infinity or zero.
      cond do
        exponent < 0 -> {:ok, if(negative, do: -0.0, else: 0.0)}
        negative -> {:ok, :neg_inf}
        true -> {:ok, :inf}
      end
  end

  defp strip_suffix(text) do
    size = byte_size(text)

    if size > 0 and :binary.last(text) in [?f, ?F, ?d, ?D] do
      binary_part(text, 0, size - 1)
    else
      text
    end
  end

  # Java's String.trim: drops bytes <= ' ' at both ends.
  defp trim(text), do: text |> trim_leading() |> trim_trailing()

  defp trim_leading(<<c, rest::binary>>) when c <= 32, do: trim_leading(rest)
  defp trim_leading(text), do: text

  defp trim_trailing(text) do
    size = byte_size(text)

    if size > 0 and :binary.last(text) <= 32 do
      trim_trailing(binary_part(text, 0, size - 1))
    else
      text
    end
  end

  @doc """
  Prints a double the way Redis does: no exponent, no trailing ".0", and just
  enough digits to read back the same number. Geo scores like 3663832614298053
  have to come out whole, not as 3.663832614298053e15.
  """
  def format_number(:inf), do: "inf"
  def format_number(:neg_inf), do: "-inf"

  def format_number(value) when is_float(value) do
    if abs(value) < 1.0e17 and trunc(value) == value do
      Integer.to_string(trunc(value))
    else
      value |> :erlang.float_to_binary([:short]) |> plain()
    end
  end

  def format_number(value) when is_integer(value), do: Integer.to_string(value)

  # Rewrites "1.5e-7" style output in plain decimal notation.
  defp plain(text) do
    {sign, text} =
      case text do
        "-" <> rest -> {"-", rest}
        rest -> {"", rest}
      end

    {mantissa, exponent} =
      case :binary.split(text, "e") do
        [m, e] -> {m, String.to_integer(e)}
        [m] -> {m, 0}
      end

    {int, frac} =
      case :binary.split(mantissa, ".") do
        [i, f] -> {i, f}
        [i] -> {i, ""}
      end

    digits = int <> frac
    point = byte_size(int) + exponent
    size = byte_size(digits)

    {int_part, frac_part} =
      cond do
        point <= 0 -> {"0", String.duplicate("0", -point) <> digits}
        point >= size -> {digits <> String.duplicate("0", point - size), ""}
        true -> {binary_part(digits, 0, point), binary_part(digits, point, size - point)}
      end

    int_part =
      case String.trim_leading(int_part, "0") do
        "" -> "0"
        trimmed -> trimmed
      end

    case String.trim_trailing(frac_part, "0") do
      "" -> sign <> int_part
      trimmed -> sign <> int_part <> "." <> trimmed
    end
  end

  @doc "Fixed decimals, like Java's %.Nf."
  def fixed(value, decimals) when is_float(value),
    do: :erlang.float_to_binary(value, decimals: decimals)

  def fixed(:inf, _decimals), do: "Infinity"
  def fixed(:neg_inf, _decimals), do: "-Infinity"
  def fixed(:nan, _decimals), do: "NaN"
end
