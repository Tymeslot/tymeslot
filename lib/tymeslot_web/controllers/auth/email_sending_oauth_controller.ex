defmodule TymeslotWeb.EmailSendingOAuthController do
  @moduledoc """
  Handles the OAuth callback that connects an account to send booking emails
  from.
  """

  use TymeslotWeb, :controller

  alias TymeslotWeb.Integrations.OAuthCallbackHandler

  @doc """
  Handles the callback of a Microsoft account connected for sending.
  """
  @spec outlook_callback(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def outlook_callback(conn, params),
    do: OAuthCallbackHandler.handle(conn, params, :microsoft_sending)
end
