defmodule TymeslotWeb.Helpers.ClientIP.ProxyRule do
  @moduledoc """
  Which peers may forward for a visitor, and which forwarded addresses are
  proxy hops: the decisions `TymeslotWeb.Helpers.ClientIP` resolves a visitor's
  address with.

  Every path builds its rule with `new/2`, so the conn path and both socket
  paths cannot apply different ones.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Security.PrivateIPv6
  alias Tymeslot.Security.TrustedProxies

  @enforce_keys [:trust_private_clients?, :trust_private_peers?, :trusted_proxies]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          trust_private_clients?: boolean(),
          trust_private_peers?: boolean(),
          trusted_proxies: [TrustedProxies.block()]
        }

  # The ranges `loopback?/1` and `private?/1` match, in CIDR form.
  @private_blocks ~w[127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 ::1/128 fc00::/7]

  @doc """
  The rule for the given `:trust_private_client_ips` decision and
  `:trusted_proxies` ranges, which are parsed once here. `:trust_private_peers`
  is read from config.
  """
  @spec new(boolean(), [String.t()]) :: t()
  def new(trust_private_clients?, trusted_proxies) do
    %__MODULE__{
      trust_private_clients?: trust_private_clients?,
      trust_private_peers?: AppEnv.get_env(:tymeslot, :trust_private_peers, true),
      trusted_proxies: Enum.map(trusted_proxies, &TrustedProxies.parse!/1)
    }
  end

  @doc "The loopback and private ranges, in the CIDR form `RemoteIp` takes."
  @spec private_blocks() :: [String.t()]
  def private_blocks, do: @private_blocks

  @doc """
  May a peer at `address` name the visitor it forwards for?

  A loopback peer and one in a `:trusted_proxies` range may. So may a private
  one, as a local reverse proxy, unless `:trust_private_peers` is off.

  `:trust_private_client_ips` deliberately does not move this line. It answers
  "may a private *forwarded* address name a visitor?", whereas this answers
  "may this peer speak for someone else?"; trusting a public peer's headers
  would let any visitor forge their own rate-limit key.

  The peer is unmapped first: a dual-stack listener reports an IPv4 proxy as
  the IPv4-mapped `::ffff:172.18.0.1`, which matches no IPv4 range. Left
  mapped, every request behind that proxy would resolve to the proxy's own
  address, collapsing every IP-keyed rate limit into a single bucket shared by
  all visitors.
  """
  @spec forwarding_peer?(t(), :inet.ip_address() | nil) :: boolean()
  def forwarding_peer?(_rule, nil), do: false

  def forwarding_peer?(%__MODULE__{} = rule, address) do
    address = PrivateIPv6.unmap(address)

    loopback?(address) or
      (rule.trust_private_peers? and private?(address)) or
      in_trusted_proxies?(rule, address)
  end

  @doc """
  Does this forwarded address name a hop rather than a visitor?

  The same order `RemoteIp.type/2` applies on the conn path, where `clients:`
  (the private blocks, when `:trust_private_client_ips` is on) is consulted
  before `proxies:` (`:trusted_proxies`), and both before its hardcoded
  `@reserved` list; its own `client_from/2` walks the list from the right.

  - A private address is a hop unless the flag is on, even when it also falls
    in a trusted range: `clients:` outranks `proxies:`.
  - Any other address is a hop when it falls in a trusted range.

  The two paths therefore stay in agreement in every combination. A forwarded
  address is matched against the trusted ranges as written, without
  unmapping, because `RemoteIp` matches it that way.
  """
  @spec proxy_hop?(t(), :inet.ip_address()) :: boolean()
  def proxy_hop?(%__MODULE__{} = rule, address) do
    unmapped = PrivateIPv6.unmap(address)

    if loopback?(unmapped) or private?(unmapped),
      do: not rule.trust_private_clients?,
      else: in_trusted_proxies?(rule, address)
  end

  defp in_trusted_proxies?(rule, address),
    do: Enum.any?(rule.trusted_proxies, &TrustedProxies.contains?(&1, address))

  # 127.0.0.0/8 and ::1
  defp loopback?({127, _b, _c, _d}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_address), do: false

  # RFC 1918 (10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16) and RFC 4193 (fc00::/7).
  #
  # Deliberately narrower than `PrivateIPv4.private?/1`, which also covers
  # 0.0.0.0/8, 100.64/10 and 169.254/16: that predicate answers "is this
  # unroutable?" for SSRF, whereas this one answers "may this peer speak for
  # someone else?". Trusting a CGNAT or link-local peer would let a client
  # forge `x-forwarded-for` and evade the rate limits keyed on it.
  defp private?({10, _b, _c, _d}), do: true
  defp private?({172, b, _c, _d}) when b in 16..31, do: true
  defp private?({192, 168, _c, _d}), do: true
  defp private?({a, _b, _c, _d, _e, _f, _g, _h}) when a in 0xFC00..0xFDFF, do: true
  defp private?(_address), do: false
end
