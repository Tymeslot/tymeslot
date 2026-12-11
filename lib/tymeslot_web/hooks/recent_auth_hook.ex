defmodule TymeslotWeb.Hooks.RecentAuthHook do
  @moduledoc """
  Gives a signed-in LiveView what the changes guarded by
  `Tymeslot.Auth.RecentAuth` need:

    * `:session_token`, this browser's session token, read on the server from
      the signed session. Pass it to a guarded context function as its
      `:session_token` option; it is the proof of a recent sign-in, so it
      stays in server-side assigns and is never rendered.
    * `:recent_auth_return_to`, the page being shown (path and query), kept
      current on every patch, so a passwordless user who confirms who they
      are by signing in again with their provider comes back to it.

  `TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent` reads both.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4]

  @spec on_mount(:default, map(), map(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, session, socket) do
    {:cont,
     socket
     |> assign(session_token: session["user_token"], recent_auth_return_to: nil)
     |> attach_hook(:recent_auth_return_to, :handle_params, fn _params, uri, socket ->
       {:cont, assign(socket, :recent_auth_return_to, page(uri))}
     end)}
  end

  defp page(uri) do
    case URI.parse(uri) do
      %URI{path: path, query: nil} when is_binary(path) -> path
      %URI{path: path, query: query} when is_binary(path) -> path <> "?" <> query
      _unparsable -> nil
    end
  end
end
