defmodule Redis.Glob do
  @moduledoc "Redis patterns for KEYS: * for anything, ? for one byte, [abc] / [a-z] for a set, \\ to escape."

  def matches_pattern?(pattern, text), do: matches_compiled?(compile(pattern), text)

  def compile(<<>>), do: []
  def compile(<<"*", rest::binary>>), do: [:star | compile(rest)]
  def compile(<<"?", rest::binary>>), do: [:one | compile(rest)]
  def compile(<<"\\", c, rest::binary>>), do: [{:byte, c} | compile(rest)]
  def compile(<<"\\">>), do: []

  def compile(<<"[", rest::binary>>) do
    case :binary.match(rest, "]") do
      :nomatch ->
        [{:byte, ?[} | compile(rest)]

      {pos, 1} ->
        set = binary_part(rest, 0, pos)
        tail = binary_part(rest, pos + 1, byte_size(rest) - pos - 1)
        [{:set, ranges(set)} | compile(tail)]
    end
  end

  def compile(<<c, rest::binary>>), do: [{:byte, c} | compile(rest)]

  # Inside a set, a-z is a range; ^ and \ are plain characters.
  defp ranges(<<>>), do: []
  defp ranges(<<from, ?-, to, rest::binary>>), do: [{from, to} | ranges(rest)]
  defp ranges(<<c, rest::binary>>), do: [{c, c} | ranges(rest)]

  def matches_compiled?([], <<>>), do: true
  def matches_compiled?([], _text), do: false

  def matches_compiled?([:star | tokens], text) do
    matches_compiled?(tokens, text) or
      case text do
        <<_, rest::binary>> -> matches_compiled?([:star | tokens], rest)
        <<>> -> false
      end
  end

  def matches_compiled?([:one | tokens], <<_, rest::binary>>), do: matches_compiled?(tokens, rest)
  def matches_compiled?([{:byte, c} | tokens], <<c, rest::binary>>), do: matches_compiled?(tokens, rest)

  def matches_compiled?([{:set, ranges} | tokens], <<c, rest::binary>>) do
    Enum.any?(ranges, fn {from, to} -> c >= from and c <= to end) and matches_compiled?(tokens, rest)
  end

  def matches_compiled?(_tokens, _text), do: false
end
