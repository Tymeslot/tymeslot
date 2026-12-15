defmodule TymeslotWeb.Plugs.RecordDetectedLocalePlug do
  @moduledoc """
  Records the language a signed-in user's browser or session asks for on
  their account, so that email, which has no browser to ask, can follow it
  while they have chosen no interface language
  (`Tymeslot.Emails.RecipientLocale`).

  Writes only when the language differs from the one recorded. Must run after
  `FetchCurrentUser` and `LocalePlug`.
  """

  @behaviour Plug

  import Plug.Conn

  alias Tymeslot.Auth
  alias TymeslotWeb.Plugs.LocalePlug

  @impl Plug
  @spec init(keyword()) :: keyword()
  def init(opts), do: opts

  @impl Plug
  @spec call(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def call(%{assigns: %{current_user: %{} = user}} = conn, _opts) do
    assign(
      conn,
      :current_user,
      Auth.record_detected_locale(user, LocalePlug.detected_locale(conn))
    )
  end

  def call(conn, _opts), do: conn
end
