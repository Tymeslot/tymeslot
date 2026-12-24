defmodule TymeslotWeb.Hooks.LiveNavigationHook do
  @moduledoc """
  Records the page being viewed for `TymeslotWeb.LiveNavigation`, so that links
  in shared components know which targets live navigation can reach.
  """

  import Phoenix.LiveView, only: [attach_hook: 4]

  alias Phoenix.LiveView.Socket
  alias TymeslotWeb.LiveNavigation

  @spec on_mount(:default, map(), map(), Socket.t()) :: {:cont, Socket.t()}
  def on_mount(:default, _params, _session, socket) do
    {:cont,
     attach_hook(socket, :live_navigation, :handle_params, fn _params, uri, socket ->
       LiveNavigation.put_page(socket.router, uri)
       {:cont, socket}
     end)}
  end
end
