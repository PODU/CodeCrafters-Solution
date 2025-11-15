defmodule Json do
  @moduledoc """
  Just enough JSON to print decoded bencode, written by hand to avoid a
  dependency. Values are binaries (already valid UTF-8), integers, lists, and
  `{:object, [{key, value}, ...]}` so objects keep their key order.

  The output matches Gson's compact output with HTML escaping turned off, which
  is what the Java version printed.
  """

  def encode(value), do: value |> write() |> IO.iodata_to_binary()

  defp write(string) when is_binary(string), do: [?", escape(string), ?"]
  defp write(number) when is_integer(number), do: Integer.to_string(number)
  defp write(list) when is_list(list), do: [?[, Enum.map_intersperse(list, ?,, &write/1), ?]]

  defp write({:object, entries}) do
    [?{, Enum.map_intersperse(entries, ?,, fn {key, value} -> [write(key), ?:, write(value)] end), ?}]
  end

  defp escape(string), do: for(<<char::utf8 <- string>>, do: escape_char(char))

  defp escape_char(?"), do: "\\\""
  defp escape_char(?\\), do: "\\\\"
  defp escape_char(?\t), do: "\\t"
  defp escape_char(?\n), do: "\\n"
  defp escape_char(?\r), do: "\\r"
  defp escape_char(8), do: "\\b"
  defp escape_char(12), do: "\\f"

  # Other control characters, plus the two line separators JavaScript can't have in a string.
  defp escape_char(char) when char < 0x20 or char in [0x2028, 0x2029] do
    hex = char |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0")
    "\\u" <> hex
  end

  defp escape_char(char), do: <<char::utf8>>
end
