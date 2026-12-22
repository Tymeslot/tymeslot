defmodule TymeslotWeb.LiveNavigation do
  @moduledoc """
  Link attributes for a path that may or may not be reachable by live
  navigation from the page being viewed.

  LiveView follows `navigate` and `patch` in place only within one
  `live_session` of one router. Across that boundary it logs a warning and the
  browser loads the page in full, so such a link should be a plain `href` from
  the start. Where the page and the target are both fixed, write `href` or
  `navigate` directly. A component shared by several pages cannot: the
  dashboard's chrome also surrounds the sections an overlay's router serves.
  It spreads `link_attrs/2` instead:

      <.link {LiveNavigation.link_attrs(~p"/dashboard/settings", :patch)}>

  The page is the one `TymeslotWeb.Hooks.LiveNavigationHook` recorded for this
  process, as Gettext keeps the locale. Where it recorded none, the link stays
  live, as it would be written by hand.
  """

  alias Phoenix.Router

  @key {__MODULE__, :page}

  @doc "Records the page this process shows: `uri` as served by `router`."
  @spec put_page(module(), String.t()) :: :ok
  def put_page(router, uri) do
    Process.put(@key, {router, live_session(router, uri)})
    :ok
  end

  @doc """
  The attribute that takes a visitor from the current page to `path`: `kind`
  (`:navigate` or `:patch`) when live navigation can follow it, else `:href`,
  which is also what another site's URL gets.
  """
  @spec link_attrs(String.t(), :navigate | :patch) :: [{:navigate | :patch | :href, String.t()}]
  def link_attrs(path, kind \\ :navigate) when kind in [:navigate, :patch] do
    if live?(path), do: [{kind, path}], else: [href: path]
  end

  defp live?("/" <> _rest = path) do
    case Process.get(@key) do
      nil -> true
      {_router, nil} -> false
      {router, live_session} -> live_session(router, path) == live_session
    end
  end

  defp live?(_external), do: false

  # The name of the live_session serving `uri`, or nil when it is not a
  # LiveView of `router`: a controller, another site, or a route of a router
  # it forwards to.
  defp live_session(router, uri) do
    %URI{path: path, host: host} = URI.parse(uri)

    case Router.route_info(router, "GET", path || "/", host || "") do
      %{phoenix_live_view: {_view, _action, _opts, %{name: name}}} -> name
      _other -> nil
    end
  end
end
