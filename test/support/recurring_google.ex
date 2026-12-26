defmodule Tymeslot.Test.RecurringGoogle do
  @moduledoc """
  Google accounts with one calendar each behind the Calendar API, simulated over
  the HTTP client, which keep a daily series as Google does: a master, with an
  instance for every date, each under the id Google gives it
  (`Tymeslot.Test.RecurringEvents`). An account goes by its access token.

  Only a complete listing is answered, never a delta, so a sync has to start
  without a sync token. `Tymeslot.Test.FakeGoogleCalendar` plays an account
  whose single events are moved and deleted by somebody else.
  """

  import Mox

  alias Tymeslot.Test.RecurringEvents

  @instance ~r/\A(.+)_(\d{8}T\d{6}Z)\z/

  @type google :: pid()

  @doc "Starts Google with an account, whose calendar has its address, by each token of `accounts`."
  @spec start(%{String.t() => String.t()}) :: google()
  def start(accounts) do
    {:ok, google} =
      Agent.start_link(fn -> Map.new(accounts, fn {token, _calendar} -> {token, %{}} end) end)

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, headers, _opts ->
      "Bearer " <> token = Map.new(headers)["Authorization"]
      uri = URI.parse(url)
      sent = if is_binary(body) and body != "", do: Jason.decode!(body), else: %{}
      query = URI.decode_query(uri.query || "")

      calendar = Map.fetch!(accounts, token)

      "/calendar/v3/" <> path = uri.path
      path = path |> String.split("/") |> Enum.map(&URI.decode/1)

      Agent.get_and_update(google, fn state ->
        {answer, events} = answer(state[token], method, path, {sent, query}, calendar)
        {answer, Map.put(state, token, events)}
      end)
    end)

    google
  end

  @doc "Ends the repetition of every series, as their owner would in Google Calendar."
  @spec stop_repeating(google()) :: :ok
  def stop_repeating(google) do
    Agent.update(google, fn state ->
      Map.new(state, fn {token, events} ->
        {token,
         Map.new(events, fn {id, event} ->
           {id, RecurringEvents.change(event, %{recurrence: nil, limit: nil})}
         end)}
      end)
    end)
  end

  defp answer(events, :get, ["users", "me", "calendarList"], _request, calendar) do
    listed = %{"id" => calendar, "accessRole" => "owner", "primary" => true}
    {json(200, %{"items" => [listed]}), events}
  end

  defp answer(events, method, ["calendars", calendar, "events" | path], request, calendar),
    do: answer_events(events, method, path, request, calendar)

  defp answer_events(events, :get, [], {_sent, %{"iCalUID" => uid}}, calendar) do
    items =
      for {_id, %{uid: ^uid} = event} <- events,
          item <- [master(event, calendar) | exceptions(event, calendar)],
          do: item

    {json(200, %{"items" => items}), events}
  end

  defp answer_events(events, :get, [], {_sent, query}, calendar) do
    refute_delta!(query)
    items = events |> Map.values() |> Enum.flat_map(&listed(&1, calendar))
    {json(200, %{"items" => items, "nextSyncToken" => "next-token"}), events}
  end

  defp answer_events(events, :post, [], {sent, _query}, calendar) do
    id = sent["id"] || "google#{System.unique_integer([:positive])}"
    fields = Map.merge(%{id: id, uid: "#{id}@google.com"}, fields(sent))
    event = RecurringEvents.new(fields)
    {json(200, master(event, calendar)), Map.put(events, id, event)}
  end

  defp answer_events(events, :get, [id, "instances"], _request, calendar),
    do: {json(200, %{"items" => listed(Map.fetch!(events, id), calendar)}), events}

  defp answer_events(events, method, [id], {sent, _query}, calendar) do
    case find(events, id) do
      {event, nil} -> answer_event(events, method, event, sent, calendar)
      {event, slot} -> answer_instance(events, method, {event, slot}, sent, calendar)
      nil -> {json(404, %{"error" => %{"message" => "Not Found"}}), events}
    end
  end

  defp answer_event(events, :get, event, _sent, calendar),
    do: {json(200, master(event, calendar)), events}

  defp answer_event(events, :delete, event, _sent, _calendar),
    do: {no_content(), Map.delete(events, event.id)}

  defp answer_event(events, method, event, sent, calendar) when method in [:put, :patch] do
    changes = fields(sent)

    changes =
      if method == :put,
        do: Map.merge(%{recurrence: nil, limit: nil}, changes),
        else: %{changes | body: Map.merge(event.body, changes.body)}

    event = RecurringEvents.change(event, changes)
    {json(200, master(event, calendar)), Map.put(events, event.id, event)}
  end

  defp answer_instance(events, :get, {event, slot}, _sent, calendar),
    do: {json(200, instance(event, RecurringEvents.occurrence(event, slot), calendar)), events}

  defp answer_instance(events, :delete, {event, slot}, _sent, _calendar) do
    event = RecurringEvents.change_occurrence(event, slot, :cancelled)
    {no_content(), Map.put(events, event.id, event)}
  end

  defp answer_instance(events, method, {event, slot}, sent, calendar)
       when method in [:put, :patch] do
    changes = Map.take(fields(sent), [:start, :end, :body])
    body = RecurringEvents.occurrence(event, slot).body

    changes =
      if method == :patch, do: %{changes | body: Map.merge(body, changes.body)}, else: changes

    event = RecurringEvents.change_occurrence(event, slot, changes)

    {json(200, instance(event, RecurringEvents.occurrence(event, slot), calendar)),
     Map.put(events, event.id, event)}
  end

  defp find(events, id) do
    with nil <- events[id],
         [_id, master_id, stamp] <- Regex.run(@instance, id),
         %{} = event <- events[master_id],
         {:ok, slot, 0} <- DateTime.from_iso8601(stamp, :basic),
         %{} <- RecurringEvents.occurrence(event, slot) do
      {event, slot}
    else
      %{} = event -> {event, nil}
      _none -> nil
    end
  end

  defp fields(sent) do
    {timing, body} = Map.split(sent, ["start", "end", "recurrence", "id"])

    %{body: body}
    |> put_time(:start, timing["start"])
    |> put_time(:end, timing["end"])
    |> put_recurrence(timing["recurrence"])
  end

  # Every time the journeys write is in UTC.
  defp put_time(fields, _key, nil), do: fields

  defp put_time(fields, key, %{"dateTime" => value}) do
    at = value |> NaiveDateTime.from_iso8601!() |> NaiveDateTime.truncate(:second)
    Map.put(fields, key, DateTime.from_naive!(at, "Etc/UTC"))
  end

  defp put_recurrence(fields, lines) when lines in [nil, []], do: fields

  defp put_recurrence(fields, ["RRULE:FREQ=DAILY;" <> parts] = lines) do
    limit =
      parts
      |> String.split(";")
      |> Enum.find_value(fn
        "COUNT=" <> count ->
          {:count, String.to_integer(count)}

        "UNTIL=" <> last ->
          {:ok, last, 0} = DateTime.from_iso8601(last, :basic)
          {:until, last}

        _other ->
          nil
      end)

    Map.merge(fields, %{recurrence: lines, limit: limit})
  end

  defp listed(%{recurrence: nil} = event, calendar), do: [master(event, calendar)]

  defp listed(event, calendar),
    do: event |> RecurringEvents.occurrences() |> Enum.map(&instance(event, &1, calendar))

  defp exceptions(event, calendar) do
    for {slot, exception} <- event.exceptions do
      case exception do
        :cancelled ->
          %{
            "id" => instance_id(event, slot),
            "status" => "cancelled",
            "recurringEventId" => event.id,
            "originalStartTime" => time(slot)
          }

        _changed ->
          instance(event, RecurringEvents.occurrence(event, slot), calendar)
      end
    end
  end

  defp master(event, calendar) do
    shown = shown(event.body, event, calendar)
    shown = Map.merge(shown, %{"id" => event.id, "iCalUID" => event.uid})
    if event.recurrence, do: Map.put(shown, "recurrence", event.recurrence), else: shown
  end

  defp instance(event, occurrence, calendar) do
    Map.merge(shown(occurrence.body, occurrence, calendar), %{
      "id" => instance_id(event, occurrence.slot),
      "iCalUID" => event.uid,
      "recurringEventId" => event.id,
      "originalStartTime" => time(occurrence.slot)
    })
  end

  defp shown(body, timing, calendar) do
    Map.merge(body, %{
      "status" => "confirmed",
      "organizer" => %{"email" => calendar, "self" => true},
      "start" => time(timing.start),
      "end" => time(timing.end)
    })
  end

  defp instance_id(event, slot), do: "#{event.id}_#{Calendar.strftime(slot, "%Y%m%dT%H%M%SZ")}"

  defp time(at), do: %{"dateTime" => DateTime.to_iso8601(at), "timeZone" => "Etc/UTC"}

  defp refute_delta!(%{"syncToken" => _token}), do: raise("no delta is simulated")
  defp refute_delta!(_listing), do: :ok

  defp no_content, do: {:ok, %Req.Response{status: 204, body: ""}}
  defp json(status, body), do: {:ok, %Req.Response{status: status, body: Jason.encode!(body)}}
end
