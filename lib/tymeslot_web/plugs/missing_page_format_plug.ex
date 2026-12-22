defmodule TymeslotWeb.Plugs.MissingPageFormatPlug do
  @moduledoc """
  Lets a page that does not exist answer 404 whatever format was asked for.

  The browser pipelines accept `html` alone, so a request for an image or for
  JSON is refused with a 406 before anything can say that there is nothing at
  that path. Probes, uptime checks and agents read a 406 as a fault, and a page
  that exists should keep giving it. So this plug runs ahead of those pipelines
  and, only where the page is missing, drops the `Accept` header: the request
  then gets the 404 a browser would.

  ## Options

    * `:missing` - which requests are for a missing page. `:always` for a
      route that only answers 404. `:unknown_username` for the public booking
      routes, whose wildcards also match every other unknown path of up to three
      segments (`/ads.txt`, `/.well-known/x`): the page is missing when its first
      segment names no organiser.
  """

  @behaviour Plug

  import Plug.Conn, only: [delete_req_header: 2, get_req_header: 2]

  alias Tymeslot.Demo
  alias Tymeslot.Profiles

  @impl Plug
  def init(opts), do: Keyword.fetch!(opts, :missing)

  @impl Plug
  def call(conn, missing) do
    if not takes_html?(conn) and missing?(conn, missing),
      do: delete_req_header(conn, "accept"),
      else: conn
  end

  # Checked first, so that a browser's request never costs the lookup.
  defp takes_html?(conn) do
    case get_req_header(conn, "accept") do
      [] -> true
      [accept | _rest] -> accept =~ "text/html" or accept =~ "*/*"
    end
  end

  defp missing?(_conn, :always), do: true

  defp missing?(%{path_params: %{"username" => username}}, :unknown_username) do
    username = String.downcase(username)

    not Demo.demo_username?(username) and is_nil(Profiles.get_profile_by_username(username))
  end
end
