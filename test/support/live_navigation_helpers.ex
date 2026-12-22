defmodule TymeslotWeb.LiveNavigationHelpers do
  @moduledoc """
  Finds the live links of a rendered page that LiveView could not follow.

  LiveViewTest follows a `navigate` link whatever its target, so a link
  that crosses a `live_session` or router boundary passes an ordinary test and
  only shows as a warning and a full page load in a browser.
  """

  alias Phoenix.LiveView.Route

  @doc """
  The targets of every live link in `html` (`navigate`, `patch` and
  `JS.navigate`) that leaves the `live_session` of `page`, both routed by
  `router`. An empty list means that live navigation works for all of them.

  Raises when `page` is not a LiveView of `router`, or when the page holds no
  live link at all: the list would be empty for the wrong reason.
  """
  @spec crossing_links(String.t(), String.t(), module()) :: [String.t()]
  def crossing_links(html, page, router) do
    session =
      live_session(page, router) || raise "#{page} is not a LiveView of #{inspect(router)}"

    case live_targets(html) do
      [] -> raise "#{page} renders no live link"
      targets -> Enum.reject(targets, &(&1 |> resolve(page) |> live_session(router) == session))
    end
  end

  @doc "The targets of every live link in `html`, without duplicates."
  @spec live_targets(String.t()) :: [String.t()]
  def live_targets(html) do
    document = Floki.parse_document!(html)

    links =
      document
      |> Floki.find(~s(a[data-phx-link="redirect"], a[data-phx-link="patch"]))
      |> Floki.attribute("href")

    commands =
      for command <- Floki.attribute(document, "[phx-click]", "phx-click"),
          {:ok, operations} when is_list(operations) <- [Jason.decode(command)],
          ["navigate", %{"href" => href}] <- operations,
          do: href

    Enum.uniq(links ++ commands)
  end

  # A `?tab=calendars` or `#top` target is relative to the page.
  defp resolve(target, page),
    do: "http://localhost" |> URI.merge(page) |> URI.merge(target) |> URI.to_string()

  defp live_session(uri, router) do
    case Route.live_link_info_without_checks(TymeslotWeb.Endpoint, router, uri) do
      {:internal, %Route{live_session: %{name: name}}} -> name
      _other -> nil
    end
  end
end
