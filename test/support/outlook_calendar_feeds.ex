defmodule Tymeslot.Test.OutlookCalendarFeeds do
  @moduledoc """
  An Outlook account with several calendars, and Graph as it sees them, for
  the tests of `Outlook.SyncCycle` refreshing every selected calendar's feed
  (`Outlook.CalendarFeed`) down to HTTP.

  Only the HTTP client is stubbed (`graph/2`): the default calendar's feed has
  nothing new unless a test answers its token, and every other calendar
  answers its own `calendarView/delta`. Several test modules drive the same
  account through a full cycle, so its fixtures live here rather than in a
  copy per module.
  """

  import Mox
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.CalendarGrid
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption

  @graph "https://graph.microsoft.com/v1.0"

  # The account's default calendar, a second calendar of its own, a calendar
  # Pat shares with it, and one Jo shares that it does not select.
  @calendar_list [
    %{"id" => "own-default", "name" => "Calendar", "primary" => true, "selected" => true},
    %{"id" => "own-projects", "name" => "Projects", "selected" => true},
    %{
      "id" => "pat-cal",
      "name" => "Calendar",
      "selected" => true,
      "owner_name" => "Pat Principal",
      "owner_address" => "pat@example.com"
    },
    %{
      "id" => "jo-cal",
      "name" => "Calendar",
      "owner_name" => "Jo",
      "owner_address" => "jo@example.com"
    }
  ]

  @doc "The account's calendars, as discovery lists them."
  @spec calendar_list() :: [map()]
  def calendar_list, do: @calendar_list

  @doc "The delta link Graph issues with `token`."
  @spec delta_link(String.t()) :: String.t()
  def delta_link(token), do: "#{@graph}/me/calendarView/delta?$deltatoken=#{token}"

  @doc """
  The account's Outlook integration, its default calendar's feed linked and
  just bootstrapped; `attrs` override the integration's fields.
  """
  @spec outlook(keyword()) :: map()
  def outlook(attrs \\ []) do
    inserted =
      insert(
        :calendar_integration,
        [
          provider: "outlook",
          provider_account_email: "host@example.com",
          oauth_scope: "Calendars.ReadWrite Calendars.ReadWrite.Shared",
          access_token_encrypted: Encryption.encrypt("valid_token"),
          refresh_token_encrypted: Encryption.encrypt("refresh_token"),
          token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
          calendar_list: @calendar_list,
          graph_delta_link: delta_link("default"),
          last_full_sync_at: DateTime.utc_now(:second)
        ] ++ attrs
      )

    reload(inserted)
  end

  @doc "The integration as stored."
  @spec reload(map()) :: map()
  def reload(integration) do
    {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
    loaded
  end

  @doc """
  Graph as this account sees it, recording every request for `requested/0`.
  `feeds` maps a calendar's first delta read (`{:start, calendar_id}`) or a
  delta link's token (`{:link, token}`) to the page it answers, and `events`
  an event path to the event. An answer may be a function that gives it, called
  as the request is made. The default calendar's feed is empty unless
  `feeds` answers its token, and an event in another person's calendar is
  not found by id from the account's own mailbox.
  """
  @spec graph(map(), map()) :: :ok
  def graph(feeds, events \\ %{}) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :request, fn :get, url, _body, _headers, _opts ->
      send(test_pid, {:graph, url})
      %URI{path: "/v1.0" <> path, query: query} = URI.parse(url)
      token = query && URI.decode_query(query)["$deltatoken"]

      cond do
        token == "default" ->
          feeds |> Map.get({:link, "default"}, page([], "default")) |> answer()

        token ->
          feeds |> Map.fetch!({:link, token}) |> answer()

        String.ends_with?(path, "/calendarView/delta") ->
          feeds |> Map.fetch!({:start, calendar(path)}) |> answer()

        true ->
          Map.get(events, path, not_found())
      end
    end)

    :ok
  end

  defp answer(fun) when is_function(fun, 0), do: fun.()
  defp answer(response), do: response

  # The default calendar's path names none.
  defp calendar(path) do
    case String.split(path, "/") do
      ["", "me", "calendars", id | _rest] -> id
      _default -> "own-default"
    end
  end

  @doc "The URLs requested of Graph since the last call."
  @spec requested() :: [String.t()]
  def requested do
    receive do
      {:graph, url} -> [url | requested()]
    after
      0 -> []
    end
  end

  @doc "A delta page of `events`, ending with the delta link of `token`."
  @spec page([map()], String.t()) :: {:ok, Req.Response.t()}
  def page(events, token),
    do:
      {:ok,
       %Req.Response{
         status: 200,
         body: Jason.encode!(%{"value" => events, "@odata.deltaLink" => delta_link(token)})
       }}

  @doc "Graph no longer honouring a delta link."
  @spec expired() :: {:ok, Req.Response.t()}
  def expired,
    do: {:ok, %Req.Response{status: 410, body: ~s({"error":{"code":"syncStateNotFound"}})}}

  @doc "Graph refusing the read."
  @spec forbidden() :: {:ok, Req.Response.t()}
  def forbidden,
    do:
      {:ok,
       %Req.Response{
         status: 403,
         body: ~s({"error":{"code":"ErrorAccessDenied","message":"Access is denied."}})
       }}

  @doc "Graph finding no such item."
  @spec not_found() :: {:ok, Req.Response.t()}
  def not_found,
    do: {:ok, %Req.Response{status: 404, body: ~s({"error":{"code":"ErrorItemNotFound"}})}}

  @doc "A Graph event, its uid `ical-<id>` unless `extra` says otherwise."
  @spec event(String.t(), String.t(), String.t(), String.t(), map()) :: map()
  def event(id, subject, from, to, extra \\ %{}),
    do:
      Map.merge(
        %{
          "id" => id,
          "iCalUId" => "ical-" <> id,
          "type" => "singleInstance",
          "subject" => subject,
          "showAs" => "busy",
          "isAllDay" => false,
          "isCancelled" => false,
          "start" => %{"dateTime" => from, "timeZone" => "UTC"},
          "end" => %{"dateTime" => to, "timeZone" => "UTC"}
        },
        extra
      )

  @doc "The calendar each event of June 2030 on the grid is filed under, by summary."
  @spec grid(map()) :: %{String.t() => String.t()}
  def grid(integration) do
    [integration.id]
    |> CalendarGrid.list_events_for_range(~U[2030-06-01 00:00:00Z], ~U[2030-06-30 00:00:00Z])
    |> Map.new(&{&1.summary, &1.provider_calendar_id})
  end

  @doc "The stored feed entry of `calendar_id`."
  @spec feed(map(), String.t()) :: map() | nil
  def feed(integration, calendar_id),
    do: Map.get(reload(integration).graph_calendar_feeds || %{}, calendar_id)

  @doc "Merges `fields` into the stored feed entry of `calendar_id`."
  @spec put_feed(map(), String.t(), map()) :: map()
  def put_feed(integration, calendar_id, fields) do
    feeds = reload(integration).graph_calendar_feeds
    outlook_feeds(integration, Map.update!(feeds, calendar_id, &Map.merge(&1, fields)))
  end

  @doc "Stores `feeds` as the integration's calendar feeds."
  @spec outlook_feeds(map(), map()) :: map()
  def outlook_feeds(integration, feeds) do
    integration
    |> Changeset.change(graph_calendar_feeds: feeds)
    |> Repo.update!()
    |> reload()
  end

  @doc """
  A booking whose calendar event is `event_id`, booked from `start_time` to
  `end_time`, its calendar last seen in step with it.
  """
  @spec booking(map(), String.t(), DateTime.t(), DateTime.t()) :: map()
  def booking(integration, event_id, start_time, end_time),
    do:
      insert(:meeting,
        organizer_user_id: integration.user_id,
        calendar_integration_id: integration.id,
        provider_event_id: event_id,
        start_time: start_time,
        end_time: end_time,
        seen_calendar_end_time: end_time
      )
end
