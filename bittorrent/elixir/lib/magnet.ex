defmodule Magnet do
  @moduledoc "A magnet link: `magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url>`"

  defstruct [:info_hash, :name, :tracker_url]

  @hash_prefix "urn:btih:"

  def parse("magnet:?" <> parameters) do
    magnet =
      parameters
      |> String.split("&")
      |> Enum.reduce(%Magnet{}, fn parameter, magnet ->
        case String.split(parameter, "=", parts: 2) do
          [key, value] -> remember(magnet, key, URI.decode_www_form(value))
          _ -> magnet
        end
      end)

    if magnet.info_hash == nil do
      raise ArgumentError, "magnet link has no xt=urn:btih: info hash"
    end

    magnet
  end

  def parse(link), do: raise(ArgumentError, "not a magnet link: #{link}")

  defp remember(magnet, "xt", @hash_prefix <> hash),
    do: %{magnet | info_hash: Base.decode16!(hash, case: :mixed)}

  defp remember(magnet, "dn", name), do: %{magnet | name: name}
  # We only use the first tracker.
  defp remember(%Magnet{tracker_url: nil} = magnet, "tr", url), do: %{magnet | tracker_url: url}
  defp remember(magnet, _key, _value), do: magnet
end
