defmodule Tymeslot.Test.FakeGoogleCalendar do
  @moduledoc """
  A Google account behind the Calendar API, simulated over the HTTP client,
  with the real Google calendar API and runtime in front of it.

  It keeps the events it is sent in the account's two calendars
  (`calendars/0`), and in the one a colleague shares with it once
  `share_calendar/1` has been called. A deleted event stays behind as a
  cancelled one that holds its id. An event moved to another calendar
  (`move/2`) keeps its id, has that calendar as its organiser, and leaves a
  cancelled event behind in the first.

  Google does not say what a write to a cancelled event does. Here it restores
  the event, so that a test fails when one is sent.
  """

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Security.Encryption

  @booking_calendar "host@example.com"
  @other_calendar "projects@group.calendar.google.com"
  @shared_calendar "pat@example.com"

  @type google :: pid()

  @doc "The calendar bookings are written to, and the account's other one."
  @spec calendars() :: {String.t(), String.t()}
  def calendars, do: {@booking_calendar, @other_calendar}

  @doc "Starts the account, and has every calendar call of the test reach it."
  @spec start() :: google()
  def start do
    with_scoped_config(:tymeslot,
      calendar_module: Operations,
      google_calendar_api_module: CalendarAPI
    )

    {:ok, google} =
      Agent.start_link(fn ->
        %{
          calendars: [@booking_calendar, @other_calendar],
          events: %{},
          failing: %{},
          after_lookup: %{},
          token_expired?: false,
          requests: []
        }
      end)

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      uri = URI.parse(url)
      sent = if is_binary(body) and body != "", do: Jason.decode!(body), else: %{}
      query = URI.decode_query(uri.query || "")
      "/calendar/v3/" <> path = uri.path
      path = path |> String.split("/") |> Enum.map(&URI.decode/1)

      answer =
        Agent.get_and_update(google, fn state ->
          state = %{state | requests: [{method, path} | state.requests]}
          answer(state, method, path, if(method == :get, do: query, else: sent))
        end)

      run_after_lookup(google, method, path)
      answer
    end)

    google
  end

  @doc """
  A Google integration of `user` on the account, booking into its first
  calendar. The other one is not selected, so no sync reads it.
  """
  @spec integration(struct()) :: struct()
  def integration(user) do
    insert(:calendar_integration,
      user: user,
      provider: "google",
      google_sync_token: "valid-token",
      oauth_scope: "https://www.googleapis.com/auth/calendar",
      access_token_encrypted: Encryption.encrypt("google-access-token"),
      refresh_token_encrypted: Encryption.encrypt("google-refresh-token"),
      token_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
      default_booking_calendar_id: @booking_calendar,
      calendar_list: [
        %{"id" => @booking_calendar, "name" => "Host", "primary" => true, "selected" => true},
        %{"id" => @other_calendar, "name" => "Projects", "selected" => false}
      ]
    )
  end

  @doc "Adds a calendar a colleague shares with the account, which it can write to."
  @spec share_calendar(google()) :: String.t()
  def share_calendar(google) do
    Agent.update(google, &%{&1 | calendars: &1.calendars ++ [@shared_calendar]})
    @shared_calendar
  end

  @doc "Drops the cancelled events of the booking calendar, which Google's delta reports once."
  @spec forget_reported(google()) :: :ok
  def forget_reported(google) do
    Agent.update(google, fn state ->
      reported? = fn {{calendar, _id}, event} ->
        calendar == @booking_calendar and event["status"] == "cancelled"
      end

      %{state | events: Map.reject(state.events, reported?)}
    end)
  end

  @doc "Has Google refuse the next delta, as it does one from a sync token it has expired."
  @spec expire_sync_token(google()) :: :ok
  def expire_sync_token(google), do: Agent.update(google, &%{&1 | token_expired?: true})

  @doc """
  Puts another account behind the integration's tokens, which has none of the
  events of the first. `"primary"` names the default calendar of either.
  """
  @spec switch_account(google()) :: :ok
  def switch_account(google), do: Agent.update(google, &%{&1 | events: %{}})

  @doc "Ends the account's access to `calendar`, whose events it then cannot find."
  @spec lose_calendar(google(), String.t()) :: :ok
  def lose_calendar(google, calendar) do
    Agent.update(google, fn state ->
      %{
        state
        | calendars: List.delete(state.calendars, calendar),
          events: Map.reject(state.events, fn {{held_in, _id}, _event} -> held_in == calendar end)
      }
    end)
  end

  @doc "Gives the account `calendar` back, with `event` in it as it was."
  @spec restore(google(), String.t(), map()) :: :ok
  def restore(google, calendar, event) do
    Agent.update(google, fn state ->
      put_event(%{state | calendars: state.calendars ++ [calendar]}, calendar, event)
    end)
  end

  @doc "Has requests for one event of `calendar` answer `status` from now on, nil for as usual."
  @spec fail_lookups(google(), String.t(), pos_integer() | nil) :: :ok
  def fail_lookups(google, calendar, status),
    do: Agent.update(google, &put_in(&1.failing[calendar], status))

  @doc "Runs `fun` once, after the next request for one event of `calendar` was answered."
  @spec after_lookup(google(), String.t(), (-> term())) :: :ok
  def after_lookup(google, calendar, fun),
    do: Agent.update(google, &put_in(&1.after_lookup[calendar], fun))

  defp run_after_lookup(google, :get, ["calendars", calendar, "events", _id]) do
    fun =
      Agent.get_and_update(google, fn state ->
        {fun, waiting} = Map.pop(state.after_lookup, calendar)
        {fun, %{state | after_lookup: waiting}}
      end)

    if fun, do: fun.()
  end

  defp run_after_lookup(_google, _method, _path), do: :ok

  @doc "Moves the event `id` of the booking calendar to the account's other one."
  @spec move(google(), String.t()) :: :ok
  def move(google, id) do
    Agent.update(google, fn state ->
      event = Map.fetch!(state.events, {@booking_calendar, id})

      state
      |> put_event(@other_calendar, Map.put(event, "organizer", organizer(@other_calendar)))
      |> put_event(@booking_calendar, cancelled(event))
    end)
  end

  @doc "Changes the event `id` in `calendar`, as its owner would in Google Calendar."
  @spec change(google(), String.t(), String.t(), map()) :: :ok
  def change(google, calendar, id, changes),
    do:
      Agent.update(
        google,
        &update_in(&1.events[{calendar, id}], fn e -> Map.merge(e, changes) end)
      )

  @doc "Deletes the event `id` of `calendar`, as its owner would in Google Calendar."
  @spec delete(google(), String.t(), String.t()) :: :ok
  def delete(google, calendar, id),
    do: Agent.update(google, &put_event(&1, calendar, cancelled(&1.events[{calendar, id}])))

  @doc "Puts the copy of `event` an attendee has into `calendar`."
  @spec put_copy(google(), String.t(), map()) :: :ok
  def put_copy(google, calendar, event) do
    copy = Map.put(event, "organizer", %{"email" => @booking_calendar})
    Agent.update(google, &put_event(&1, calendar, copy))
  end

  @doc "The events that stand, with their calendars."
  @spec live_events(google()) :: [{String.t(), map()}]
  def live_events(google) do
    for {{calendar, _id}, %{"status" => "confirmed"} = event} <- Agent.get(google, & &1.events),
        do: {calendar, event}
  end

  @doc "The requests received, newest first: the method and the path, in segments."
  @spec requests(google()) :: [{atom(), [String.t()]}]
  def requests(google), do: Agent.get(google, & &1.requests)

  defp answer(state, :get, ["users", "me", "calendarList"], _query) do
    items =
      for id <- state.calendars,
          do: %{"id" => id, "accessRole" => "writer", "primary" => id == @booking_calendar}

    {json(200, %{"items" => items}), state}
  end

  defp answer(
         %{token_expired?: true} = state,
         :get,
         ["calendars", _calendar, "events"],
         %{"syncToken" => _token}
       ),
       do: {json(410, %{"error" => %{"message" => "Gone"}}), %{state | token_expired?: false}}

  # A delta names every event of the calendar, cancelled or not; a listing over
  # a window only those that stand. Neither names a series, only its dates.
  defp answer(state, :get, ["calendars", calendar, "events"], query) do
    events = for {{^calendar, _id}, event} <- state.events, do: event

    listed =
      if query["syncToken"],
        do: events,
        else: Enum.reject(events, &(&1["status"] == "cancelled"))

    items = Enum.map(listed, &first_date/1)
    {json(200, %{"items" => items, "nextSyncToken" => "next-token"}), state}
  end

  defp answer(state, :post, ["calendars", calendar, "events"], sent) do
    id = sent["id"] || "google-chosen-#{map_size(state.events)}"

    if is_map_key(state.events, {calendar, id}),
      do: {json(409, %{"error" => %{"message" => "The requested identifier exists."}}), state},
      else: write(state, calendar, id, sent)
  end

  defp answer(state, method, ["calendars", calendar, "events", id], sent) do
    case {state.failing[calendar], state.events[{calendar, id}]} do
      {status, _event} when is_integer(status) and method == :get ->
        {json(status, %{"error" => %{"message" => "No answer"}}), state}

      {_answers, nil} ->
        {json(404, %{"error" => %{"message" => "Not Found"}}), state}

      {_answers, event} ->
        answer_event(state, method, {calendar, event}, sent)
    end
  end

  defp answer_event(state, :get, {_calendar, event}, _query), do: {json(200, event), state}

  defp answer_event(state, :put, {calendar, event}, sent),
    do: write(state, calendar, event["id"], sent)

  defp answer_event(state, :delete, {_calendar, %{"status" => "cancelled"}}, _sent),
    do: {json(410, %{"error" => %{"message" => "Resource has been deleted"}}), state}

  defp answer_event(state, :delete, {calendar, event}, _sent),
    do:
      {{:ok, %Req.Response{status: 204, body: ""}}, put_event(state, calendar, cancelled(event))}

  defp write(state, calendar, id, sent) do
    event =
      Map.merge(sent, %{
        "id" => id,
        "iCalUID" => "#{id}@google.com",
        "status" => "confirmed",
        "organizer" => organizer(calendar),
        "start" => with_offset(sent["start"]),
        "end" => with_offset(sent["end"])
      })

    {json(200, event), put_event(state, calendar, event)}
  end

  # The one date of a series that is listed here.
  defp first_date(%{"id" => id, "recurrence" => [_rule | _rules], "start" => start} = event) do
    {:ok, at, _offset} = DateTime.from_iso8601(start["dateTime"])

    event
    |> Map.delete("recurrence")
    |> Map.merge(%{
      "id" => "#{id}_#{Calendar.strftime(at, "%Y%m%dT%H%M%SZ")}",
      "recurringEventId" => id,
      "originalStartTime" => start
    })
  end

  defp first_date(event), do: event

  defp put_event(state, calendar, event), do: put_in(state.events[{calendar, event["id"]}], event)

  defp organizer(calendar), do: %{"email" => calendar, "self" => true}

  # All that is certain to be left of an event moved away.
  defp cancelled(event),
    do: event |> Map.take(["id", "iCalUID"]) |> Map.put("status", "cancelled")

  # Google answers a time with its offset in the zone it was sent with.
  defp with_offset(%{"dateTime" => local, "timeZone" => zone} = time) do
    datetime = local |> NaiveDateTime.from_iso8601!() |> DateTime.from_naive!(zone)
    %{time | "dateTime" => DateTime.to_iso8601(datetime)}
  end

  defp json(status, body), do: {:ok, %Req.Response{status: status, body: Jason.encode!(body)}}
end
