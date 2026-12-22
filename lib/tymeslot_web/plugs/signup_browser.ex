defmodule TymeslotWeb.Plugs.SignupBrowser do
  @moduledoc """
  Gives a browser signing up an id in its session, so the link emailed to
  finish the sign-up can tell whether it was opened in the same one (see
  `Tymeslot.Auth.SignupBrowser`).

  Signing out clears it with the rest of the session.
  """

  import Plug.Conn

  alias Tymeslot.Auth.SignupBrowser

  @behaviour Plug

  @session_key "signup_browser"

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if id(conn), do: conn, else: put_session(conn, @session_key, SignupBrowser.new_id())
  end

  @doc """
  The browser's id, from a conn or from a LiveView's mount session; `nil`
  when it has none.
  """
  @spec id(Plug.Conn.t() | map()) :: SignupBrowser.id() | nil
  def id(%Plug.Conn{} = conn), do: get_session(conn, @session_key)
  def id(session) when is_map(session), do: session[@session_key]
end
