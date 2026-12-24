defmodule Tymeslot.Security.IPNormaliser do
  @moduledoc """
  Truncates IP addresses before they are logged.
  """

  @doc """
  Truncates a client IP address to the network it belongs to, for a log line.

  IPv4 keeps its /24 (`"203.0.113.7"` becomes `"203.0.113.0/24"`) and IPv6
  its /48 (`"2001:db8:1:2::9"` becomes `"2001:db8:1::/48"`), which is enough
  to tell one network's traffic from another's but no longer names a
  visitor. An IPv4-mapped IPv6 address is truncated as the IPv4 address it
  carries. A comma-separated list (an `X-Forwarded-For` value) has each entry
  truncated.

  Accepts binaries, printable charlists and `:inet` address tuples. Returns
  `:error` for anything that is not an address, so the caller can decide
  what to put in its place rather than log the value as it came.

  Only for logs. Rate limiting and account lockout key on a different unit,
  the one a client actually controls (an IPv6 address's /64, IPv4 as it
  is): see `Tymeslot.Security.RateLimiter.source_key/1`.
  """
  @spec truncate_for_log(term()) :: {:ok, String.t()} | :error
  def truncate_for_log(ip) when is_binary(ip) do
    truncated =
      ip
      |> String.split(",")
      |> Enum.reduce_while([], fn entry, acc ->
        case parse(String.trim(entry)) do
          {:ok, address} -> {:cont, [truncate(address) | acc]}
          :error -> {:halt, :error}
        end
      end)

    case truncated do
      :error -> :error
      networks -> {:ok, networks |> Enum.reverse() |> Enum.join(", ")}
    end
  end

  def truncate_for_log(ip) when is_list(ip) do
    if List.ascii_printable?(ip), do: ip |> to_string() |> truncate_for_log(), else: :error
  end

  def truncate_for_log(ip) when tuple_size(ip) in [4, 8] do
    if :inet.is_ip_address(ip), do: {:ok, truncate(ip)}, else: :error
  end

  def truncate_for_log(_value), do: :error

  defp parse(string) do
    case :inet.parse_strict_address(String.to_charlist(string)) do
      {:ok, address} -> {:ok, address}
      {:error, _reason} -> :error
    end
  end

  defp truncate({a, b, c, _d}), do: "#{:inet.ntoa({a, b, c, 0})}/24"

  defp truncate({0, 0, 0, 0, 0, 0xFFFF, _high, _low} = mapped),
    do: mapped |> :inet.ipv4_mapped_ipv6_address() |> truncate()

  defp truncate({a, b, c, _d, _e, _f, _g, _h}),
    do: "#{:inet.ntoa({a, b, c, 0, 0, 0, 0, 0})}/48"
end
