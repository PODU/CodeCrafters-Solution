defmodule Tracker do
  @moduledoc "Asks an HTTP tracker which peers have the torrent."

  alias Torrent.Error

  @doc "Returns the peers as `{ip_tuple, port}` pairs."
  def peers(nil, _info_hash, _bytes_left) do
    raise Error, "magnet link has no tracker (tr=) to ask for peers"
  end

  def peers(tracker_url, info_hash, bytes_left) do
    query =
      "info_hash=#{percent_encode(info_hash)}" <>
        "&peer_id=#{PeerConnection.our_peer_id()}" <>
        "&port=6881&uploaded=0&downloaded=0" <>
        "&left=#{bytes_left}" <>
        "&compact=1"

    separator = if String.contains?(tracker_url, "?"), do: "&", else: "?"
    url = tracker_url <> separator <> query

    case url |> get() |> Bencode.decode() do
      %{"failure reason" => reason} when is_binary(reason) ->
        raise Error, "tracker refused: #{reason}"

      %{"peers" => compact} when is_binary(compact) ->
        decode_compact_peers(compact)

      _ ->
        raise Error, "tracker's answer has no compact peer list"
    end
  end

  defp get(url) do
    {:ok, _} = Application.ensure_all_started(:inets)
    ssl_options = if String.starts_with?(url, "https:"), do: ssl_options(), else: []

    http_options = [timeout: 20_000, connect_timeout: 10_000, autoredirect: true] ++ ssl_options

    case :httpc.request(:get, {String.to_charlist(url), []}, http_options, body_format: :binary) do
      {:ok, {{_version, 200, _reason}, _headers, body}} -> body
      {:ok, {{_version, status, _reason}, _headers, _body}} -> raise Error, "tracker answered with HTTP #{status}"
      {:error, reason} -> raise Error, "can't reach the tracker: #{inspect(reason)}"
    end
  end

  defp ssl_options do
    {:ok, _} = Application.ensure_all_started(:ssl)

    [
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  end

  # Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port.
  defp decode_compact_peers(compact) do
    for <<a, b, c, d, port::16 <- compact>>, do: {{a, b, c, d}, port}
  end

  # URL-encodes raw bytes. The info hash is binary, so URI.encode_www_form (which wants text) won't do.
  defp percent_encode(bytes) do
    for <<byte <- bytes>>, into: "" do
      if byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in [?-, ?_, ?., ?~] do
        <<byte>>
      else
        "%" <> Base.encode16(<<byte>>)
      end
    end
  end

  def describe({host, port}) when is_tuple(host), do: "#{:inet.ntoa(host)}:#{port}"
  def describe({host, port}), do: "#{host}:#{port}"
end
