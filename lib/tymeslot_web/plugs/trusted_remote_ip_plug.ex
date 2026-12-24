defmodule TymeslotWeb.Plugs.TrustedRemoteIpPlug do
  @moduledoc """
  `RemoteIp`, run only for a connection from a peer that may forward for a
  visitor (`TymeslotWeb.Helpers.ClientIP.trusted_forwarder?/1`).

  `RemoteIp` reads the forwarded headers whatever address connected. Where no
  proxy sits in front of the app (a container port published straight to the
  internet, a layer-4 load balancer), nothing appends the real address to
  those headers, so a visitor could name any address as its own: another
  visitor's, to get it rate limited or banned. From any other peer the headers
  are ignored and `conn.remote_ip` stays the peer's address. A published port
  that Docker's userland proxy relays needs `:trust_private_peers` off for that
  to hold (see `TymeslotWeb.Helpers.ClientIP`).

  Takes `RemoteIp`'s options unchanged.
  """

  @behaviour Plug

  alias TymeslotWeb.Helpers.ClientIP

  @impl Plug
  def init(opts), do: RemoteIp.init(opts)

  @impl Plug
  def call(%Plug.Conn{remote_ip: peer} = conn, opts) do
    if ClientIP.trusted_forwarder?(peer), do: RemoteIp.call(conn, opts), else: conn
  end
end
