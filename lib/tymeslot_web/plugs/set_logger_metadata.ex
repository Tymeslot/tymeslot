defmodule TymeslotWeb.Plugs.SetLoggerMetadata do
  @moduledoc """
  Tags the request's log lines and errors with the signed-in user, or with
  none.

  It runs in the endpoint, where nobody is signed in yet, to clear the user of
  the request the same process served before, and again in the router's
  pipelines once the user is known.
  """

  @behaviour Plug

  alias Tymeslot.Infrastructure.ErrorTracking

  @impl Plug
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @impl Plug
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(conn, _opts) do
    # Always set, `nil` included: a connection's process serves one request
    # after another, and must not hand the previous one's user_id on.
    user_id =
      case conn.assigns[:current_user] do
        %{id: id} -> id
        _no_user -> nil
      end

    ErrorTracking.put_context(user_id: user_id)
    conn
  end
end
