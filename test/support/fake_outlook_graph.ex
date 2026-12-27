defmodule Tymeslot.Test.FakeOutlookGraph do
  @moduledoc """
  An Outlook mailbox behind Microsoft Graph, simulated over the HTTP client,
  with the real Outlook calendar API and runtime in front of it.

  It keeps the events it is sent, each in one of the account's two calendars
  (`calendars/0`), and answers a create carrying a `transactionId` it has seen
  with the event that id first wrote, deleted or not, which is what
  `transactionId` is for. An event moved to the other calendar (`move/2`) gets
  another id and keeps its iCalendar UID.

  A delta read of the mailbox lists the events that stand and then no change, and
  every subscription created gets an id of its own.

  `lose_next_create_answer/1` has the next create store its event and then
  answer with the `Req.TransportError` a receive timeout produces.
  """

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Ecto.UUID
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.TymeslotFingerprint
  alias Tymeslot.Integrations.Calendar.Runtime.Operations

  @booking_calendar "AAMk-calendar"
  @other_calendar "AAMk-projects"
  @refusing_calendar "AAMk-shared-by-pat"

  @type graph :: pid()

  @doc "The calendar bookings are written to, and the account's other one."
  @spec calendars() :: {String.t(), String.t()}
  def calendars, do: {@booking_calendar, @other_calendar}

  @doc "Starts the mailbox, and has every calendar call of the test reach it."
  @spec start() :: graph()
  def start do
    with_scoped_config(:tymeslot,
      calendar_module: Operations,
      outlook_calendar_api_module: CalendarAPI
    )

    {:ok, graph} =
      Agent.start_link(fn ->
        %{
          events: %{},
          lose_next: false,
          fail_searches: false,
          refuse_shared: false,
          refuse_mark_filter: [],
          subscriptions: 0,
          written: []
        }
      end)

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      uri = URI.parse(url)
      sent = if is_binary(body) and body != "", do: Jason.decode!(body), else: %{}
      query = URI.decode_query(uri.query || "")
      "/v1.0/" <> path = uri.path

      path =
        path |> String.replace_prefix("me/", "") |> String.split("/") |> Enum.map(&URI.decode/1)

      Agent.get_and_update(graph, fn state ->
        state =
          if method == :get, do: state, else: %{state | written: [{method, path} | state.written]}

        answer(state, method, path, if(method == :get, do: query, else: sent))
      end)
    end)

    graph
  end

  @doc "The next create writes its event, and its answer never arrives."
  @spec lose_next_create_answer(graph()) :: :ok
  def lose_next_create_answer(graph), do: Agent.update(graph, &%{&1 | lose_next: true})

  @doc "Whether searches of a calendar's events answer 503 from now on."
  @spec fail_searches(graph(), boolean()) :: :ok
  def fail_searches(graph, fail?), do: Agent.update(graph, &%{&1 | fail_searches: fail?})

  @doc "Adds a calendar a colleague shares with the account, which refuses to be searched."
  @spec share_refusing_calendar(graph()) :: :ok
  def share_refusing_calendar(graph), do: Agent.update(graph, &%{&1 | refuse_shared: true})

  @doc """
  Has searches by an extended property refused, as Graph may outside the paths
  it documents the filter for: `:calendars` for those of one calendar,
  `:mailbox` for those of `/me/events`.
  """
  @spec refuse_mark_filter(graph(), [:calendars | :mailbox]) :: :ok
  def refuse_mark_filter(graph, where),
    do: Agent.update(graph, &%{&1 | refuse_mark_filter: where})

  @doc "Deletes the event `id`, as its owner would in Outlook."
  @spec delete(graph(), String.t()) :: :ok
  def delete(graph, id), do: Agent.update(graph, &put_deleted(&1, &1.events[id]))

  @doc "Moves the event `id` to the other calendar, and returns its new id."
  @spec move(graph(), String.t()) :: String.t()
  def move(graph, id) do
    Agent.get_and_update(graph, fn state ->
      {event, events} = Map.pop!(state.events, id)
      moved = Map.merge(event, %{"id" => id <> "-moved", "calendar" => @other_calendar})
      {moved["id"], %{state | events: Map.put(events, moved["id"], moved)}}
    end)
  end

  @doc """
  Puts another account behind the integration's tokens, which has none of the
  events of the first.
  """
  @spec switch_account(graph()) :: :ok
  def switch_account(graph), do: Agent.update(graph, &%{&1 | events: %{}})

  @doc "Puts `event` into the calendar for bookings, as somebody else's program would."
  @spec put(graph(), map()) :: :ok
  def put(graph, event) do
    event = Map.put_new(event, "calendar", @booking_calendar)
    Agent.update(graph, &put_in(&1.events[event["id"]], event))
  end

  @doc "The events that stand, in any calendar."
  @spec live_events(graph()) :: [map()]
  def live_events(graph), do: Agent.get(graph, &standing/1)

  @doc "The event `id`, deleted or not."
  @spec event(graph(), String.t()) :: map() | nil
  def event(graph, id), do: Agent.get(graph, & &1.events[id])

  @doc "The writes received, newest first: the method and the path under `/me`, in segments."
  @spec written(graph()) :: [{atom(), [String.t()]}]
  def written(graph), do: Agent.get(graph, & &1.written)

  defp answer(state, :post, ["subscriptions"], sent) do
    count = state.subscriptions + 1
    subscription = Map.put(sent, "id", "subscription-#{count}")
    {json(201, subscription), %{state | subscriptions: count}}
  end

  defp answer(state, :post, path, sent) do
    event = replayed(state, sent["transactionId"]) || new_event(state, calendar(path), sent)

    reply =
      if state.lose_next,
        do: {:error, %Req.TransportError{reason: :timeout}},
        else: json(201, event)

    {reply, %{put_in(state.events[event["id"]], event) | lose_next: false}}
  end

  defp answer(state, :get, ["calendarView", "delta"], query) do
    events =
      if query["$deltatoken"],
        do: [],
        else:
          for(%{"calendar" => @booking_calendar} = event <- standing(state), do: in_utc(event))

    link = "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=latest"
    {json(200, %{"value" => events, "@odata.deltaLink" => link}), state}
  end

  defp answer(state, :get, ["calendars"], _query) do
    calendars =
      for id <- [@booking_calendar, @other_calendar], do: %{"id" => id, "canEdit" => true}

    shared = %{
      "id" => @refusing_calendar,
      "canEdit" => true,
      "owner" => %{"name" => "Pat", "address" => "pat@example.com"}
    }

    {json(200, %{"value" => if(state.refuse_shared, do: calendars ++ [shared], else: calendars)}),
     state}
  end

  defp answer(state, :get, ["calendars", @refusing_calendar, "events"], _query),
    do: {json(403, %{"error" => %{"code" => "ErrorAccessDenied"}}), state}

  defp answer(state, :get, ["calendars", calendar, "events"], %{"$filter" => filter}),
    do: {search(state, :calendars, filter, &(&1["calendar"] == calendar)), state}

  # The mailbox's events, which some describe as those of its default calendar.
  defp answer(state, :get, ["events"], %{"$filter" => filter}),
    do: {search(state, :mailbox, filter, &(&1["calendar"] == @booking_calendar)), state}

  defp answer(state, method, path, sent) do
    calendar = calendar(path)
    id = List.last(path)

    case state.events[id] do
      %{"calendar" => in_calendar} = event when calendar in [nil, in_calendar] ->
        if event["deleted"],
          do: {not_found(), state},
          else: answer_event(state, method, event, sent)

      _none_there ->
        {if(match?({:ok, _uuid}, UUID.cast(id)), do: malformed_id(), else: not_found()), state}
    end
  end

  defp search(%{fail_searches: true}, _where, _filter, _in_scope?),
    do: json(503, %{"error" => %{"code" => "ServiceUnavailable"}})

  defp search(state, where, filter, in_scope?) do
    if where in state.refuse_mark_filter and String.starts_with?(filter, "singleValue"),
      do: json(400, %{"error" => %{"code" => "ErrorInvalidRestriction"}}),
      else:
        json(200, %{
          "value" => Enum.filter(standing(state), &(in_scope?.(&1) and matches?(&1, filter)))
        })
  end

  defp answer_event(state, :get, event, _query), do: {json(200, in_utc(event)), state}

  defp answer_event(state, :patch, event, sent) do
    event = Map.merge(event, sent)
    {json(200, event), put_in(state.events[event["id"]], event)}
  end

  defp answer_event(state, :delete, event, _sent),
    do: {{:ok, %Req.Response{status: 204, body: ""}}, put_deleted(state, event)}

  # A read asks for its times in UTC (`Prefer: outlook.timezone`).
  defp in_utc(event) do
    Enum.reduce(["start", "end"], event, fn field, event ->
      case event[field] do
        %{"dateTime" => local, "timeZone" => zone} ->
          utc = local |> NaiveDateTime.from_iso8601!() |> DateTime.from_naive!(zone)
          utc = utc |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()
          %{event | field => %{"dateTime" => NaiveDateTime.to_iso8601(utc), "timeZone" => "UTC"}}

        _none ->
          event
      end
    end)
  end

  defp calendar(["calendars", id | _rest]), do: id
  defp calendar(["events" | _rest]), do: nil

  defp matches?(event, "iCalUId eq '" <> uid),
    do: event["iCalUId"] == String.trim_trailing(uid, "'")

  # The one form Graph documents for a filter by an extended property.
  defp matches?(event, filter) do
    id = Regex.escape(TymeslotFingerprint.creation_property_id())

    [_filter, value] =
      Regex.run(
        ~r/^singleValueExtendedProperties\/Any\(ep: ep\/id eq '#{id}' and ep\/value eq '(\w+)'\)$/,
        filter
      )

    Enum.any?(event["singleValueExtendedProperties"] || [], &(&1["value"] == value))
  end

  defp replayed(_state, nil), do: nil

  defp replayed(state, transaction_id),
    do: state.events |> Map.values() |> Enum.find(&(&1["transactionId"] == transaction_id))

  defp new_event(state, calendar, sent) do
    id = "AAMk-event-#{map_size(state.events) + 1}"

    Map.merge(sent, %{
      "id" => id,
      "iCalUId" => "ical-#{id}",
      "calendar" => calendar || @booking_calendar,
      "isOrganizer" => true
    })
  end

  defp put_deleted(state, event),
    do: put_in(state.events[event["id"]], Map.put(event, "deleted", true))

  defp standing(state), do: state.events |> Map.values() |> Enum.reject(& &1["deleted"])

  # What Graph is taken to answer to an id it never minted. It does not document
  # it, so nothing may depend on it: Tymeslot must not send one.
  defp malformed_id, do: json(400, %{"error" => %{"code" => "ErrorInvalidIdMalformed"}})

  defp not_found, do: json(404, %{"error" => %{"code" => "ErrorItemNotFound"}})

  defp json(status, body), do: {:ok, %Req.Response{status: status, body: Jason.encode!(body)}}
end
