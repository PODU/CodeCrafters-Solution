defmodule Redis.Rdb do
  @moduledoc """
  Reads RDB snapshots. Only string values are supported, which covers the
  challenge. The file layout is described at https://rdb.fnordig.de/file_format.html
  """

  alias Redis.Db

  @metadata 0xFA
  @resize_db 0xFB
  @expire_millis 0xFC
  @expire_seconds 0xFD
  @select_db 0xFE
  @end_of_file 0xFF
  @string_value 0x00

  @doc "Loads `<dir>/<dbfilename>`. A missing file just means we start out empty."
  def load_file(state, path) do
    if File.regular?(path), do: load(state, File.read!(path)), else: state
  end

  @doc "Loads snapshot bytes into the keyspace. Anything unreadable stops the load there."
  def load(state, <<"REDIS", _version::binary-size(4), rest::binary>>) do
    {state, result} = entries(rest, nil, state)

    case result do
      :ok -> state
      {:error, reason} ->
        IO.puts("Stopped reading the RDB file: #{reason}")
        state
    end
  end

  def load(state, _data) do
    IO.puts("Not an RDB file, ignoring it")
    state
  end

  defp entries(<<>>, _expires_at, state), do: {state, :ok}
  # A checksum follows, which we don't bother checking.
  defp entries(<<@end_of_file, _::binary>>, _expires_at, state), do: {state, :ok}

  defp entries(<<opcode, rest::binary>>, expires_at, state) do
    case step(opcode, rest, expires_at, state) do
      {:ok, rest, expires_at, state} -> entries(rest, expires_at, state)
      {:error, reason} -> {state, {:error, reason}}
    end
  rescue
    error in [MatchError, CaseClauseError, FunctionClauseError] ->
      {state, {:error, Exception.message(error)}}
  end

  defp step(@metadata, rest, expires_at, state) do
    {_name, rest} = read_string(rest)
    {_value, rest} = read_string(rest)
    {:ok, rest, expires_at, state}
  end

  defp step(@select_db, rest, expires_at, state) do
    {_db, rest} = read_length(rest)
    {:ok, rest, expires_at, state}
  end

  defp step(@resize_db, rest, expires_at, state) do
    {_keys, rest} = read_length(rest)
    {_expiring, rest} = read_length(rest)
    {:ok, rest, expires_at, state}
  end

  defp step(@expire_seconds, <<seconds::little-unsigned-32, rest::binary>>, _expires_at, state),
    do: {:ok, rest, seconds * 1000, state}

  defp step(@expire_millis, <<millis::little-signed-64, rest::binary>>, _expires_at, state),
    do: {:ok, rest, millis, state}

  defp step(@string_value, rest, expires_at, state) do
    {key, rest} = read_string(rest)
    {value, rest} = read_string(rest)

    state =
      if expires_at == nil or expires_at > Db.now() do
        state
        |> Db.put(key, {:string, value})
        |> Db.expire_at(key, expires_at)
      else
        state
      end

    {:ok, rest, nil, state}
  end

  defp step(opcode, _rest, _expires_at, _state),
    do: {:error, "unsupported RDB value type #{opcode}"}

  # The top two bits of the first byte say how the length is stored: 6 bits,
  # 14 bits, or a full 4 bytes. 0b11 means one of the special string encodings.
  defp read_length(<<0::2, n::6, rest::binary>>), do: {n, rest}
  defp read_length(<<1::2, n::14, rest::binary>>), do: {n, rest}
  defp read_length(<<2::2, _::6, n::big-unsigned-32, rest::binary>>), do: {n, rest}

  # Small numbers are stored as little-endian integers rather than text.
  defp read_string(<<3::2, 0::6, n::signed-8, rest::binary>>), do: {Integer.to_string(n), rest}
  defp read_string(<<3::2, 1::6, n::little-signed-16, rest::binary>>), do: {Integer.to_string(n), rest}
  defp read_string(<<3::2, 2::6, n::little-signed-32, rest::binary>>), do: {Integer.to_string(n), rest}

  defp read_string(data) do
    {size, rest} = read_length(data)
    <<value::binary-size(size), rest::binary>> = rest
    {value, rest}
  end
end
