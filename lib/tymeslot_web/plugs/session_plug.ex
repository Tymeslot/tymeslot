defmodule TymeslotWeb.Plugs.SessionPlug do
  @moduledoc """
  `Plug.Session` with the cookie's `Secure` attribute following the scheme of
  the endpoint's configured URL: set unless that scheme is `http`.

  The scheme is set at boot (`URL_SCHEME`), so it cannot be fixed when the
  endpoint compiles. A browser refuses a `Secure` cookie from a plain-http page
  on any host but localhost, so an install reached as `http://192.168.1.10:4000`
  would otherwise get no session: every form fails its CSRF check and every
  live page reloads. The request's own scheme cannot decide it, because behind
  a TLS-terminating proxy every request arrives over plain http.

  Takes `Plug.Session`'s options, less `:secure`.
  """

  @behaviour Plug

  alias Plug.Session

  @impl Plug
  def init(opts) do
    %{
      secure: Session.init(Keyword.put(opts, :secure, true)),
      plain: Session.init(Keyword.put(opts, :secure, false))
    }
  end

  @impl Plug
  def call(conn, %{secure: secure, plain: plain}) do
    Session.call(conn, if(secure_scheme?(conn), do: secure, else: plain))
  end

  defp secure_scheme?(%Plug.Conn{private: %{phoenix_endpoint: endpoint}}),
    do: endpoint.struct_url().scheme != "http"
end
