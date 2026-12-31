defmodule Tymeslot.Test.RecurringOutlook do
  @moduledoc """
  Outlook mailboxes with one calendar each behind Microsoft Graph, simulated over
  the HTTP client, which keep a daily series as Graph does: a master, with an
  occurrence for every date, each with an id and an iCalendar UID of its own
  (`Tymeslot.Test.RecurringEvents`). A mailbox goes by its access token.

  An occurrence's UID is made of its master's and the date the series puts it
  on, as Exchange makes it, so that a series moved by a day gives each occurrence
  the UID its neighbour had. A `calendarView/delta` lists every event, an
  occurrence never changed on its own by its identity and timing alone, and names
  as removed those the one before it listed that are gone.
  `Tymeslot.Test.FakeOutlookGraph` plays a mailbox whose single events are moved
  and deleted by somebody else.
  """

  import Mox

  alias Tymeslot.Test.RecurringEvents

  @occurrence ~r/\Aocc-(.+)-(\d{8}T\d{6}Z)\z/
  @delta_link "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=next"

  @type graph :: pid()

  @doc "Starts Graph with a mailbox, whose calendar has the id named, by each token of `accounts`."
  @spec start(%{String.t() => String.t()}) :: graph()
  def start(accounts) do
    {:ok, graph} =
      Agent.start_link(fn ->
        Map.new(accounts, fn {token, _calendar} -> {token, %{events: %{}, listed: []}} end)
      end)

    stub(Tymeslot.HTTPClientMock, :request, fn method, url, body, headers, _opts ->
      "Bearer " <> token = Map.new(headers)["Authorization"]
      uri = URI.parse(url)
      sent = if is_binary(body) and body != "", do: Jason.decode!(body), else: %{}
      calendar = Map.fetch!(accounts, token)
      "/v1.0/me/" <> path = uri.path

      path =
        case path |> String.split("/") |> Enum.map(&URI.decode/1) do
          ["calendars", ^calendar | path] -> path
          path -> path
        end

      Agent.get_and_update(graph, fn state ->
        {answer, mailbox} = answer_mailbox(state[token], method, path, sent, calendar)
        {answer, Map.put(state, token, mailbox)}
      end)
    end)

    graph
  end

  @doc "Ends the repetition of every series, as their owner would in Outlook."
  @spec stop_repeating(graph()) :: :ok
  def stop_repeating(graph) do
    Agent.update(graph, fn state ->
      Map.new(state, fn {token, mailbox} ->
        events =
          Map.new(mailbox.events, fn {id, event} ->
            {id, RecurringEvents.change(event, %{recurrence: nil, limit: nil})}
          end)

        {token, %{mailbox | events: events}}
      end)
    end)
  end

  defp answer_mailbox(mailbox, :get, ["calendarView", "delta"], _sent, _calendar) do
    listed = mailbox.events |> Map.values() |> Enum.flat_map(&listed/1)
    ids = Enum.map(listed, & &1["id"])

    removed =
      for id <- mailbox.listed -- ids, do: %{"id" => id, "@removed" => %{"reason" => "deleted"}}

    {json(200, %{"value" => listed ++ removed, "@odata.deltaLink" => @delta_link}),
     %{mailbox | listed: ids}}
  end

  defp answer_mailbox(mailbox, method, path, sent, calendar) do
    {answer, events} = answer(mailbox.events, method, path, sent, calendar)
    {answer, %{mailbox | events: events}}
  end

  defp answer(events, :get, ["calendars"], _sent, calendar) do
    listed = %{"id" => calendar, "canEdit" => true, "isDefaultCalendar" => true}
    {json(200, %{"value" => [listed]}), events}
  end

  defp answer(events, :post, ["events"], sent, _calendar) do
    id = "AAMk#{System.unique_integer([:positive])}"
    event = RecurringEvents.new(Map.merge(%{id: id, uid: "ical-#{id}"}, fields(sent)))
    {json(201, master(event)), Map.put(events, id, event)}
  end

  defp answer(events, :get, ["events", _id, "calendar"], _sent, calendar),
    do: {json(200, %{"id" => calendar}), events}

  defp answer(events, :get, ["events", id, "instances"], _sent, _calendar),
    do: {json(200, %{"value" => occurrences(Map.fetch!(events, id))}), events}

  defp answer(events, method, ["events", id], sent, _calendar) do
    case find(events, id) do
      {event, nil} -> answer_event(events, method, event, sent)
      {event, slot} -> answer_occurrence(events, method, {event, slot}, sent)
      nil -> {json(404, %{"error" => %{"code" => "ErrorItemNotFound"}}), events}
    end
  end

  defp answer_event(events, :get, event, _sent), do: {json(200, master(event)), events}

  defp answer_event(events, :delete, event, _sent),
    do: {no_content(), Map.delete(events, event.id)}

  defp answer_event(events, :patch, event, sent) do
    changes = fields(sent)
    changes = %{changes | body: Map.merge(event.body, changes.body)}
    event = RecurringEvents.change(event, changes)
    {json(200, master(event)), Map.put(events, event.id, event)}
  end

  defp answer_occurrence(events, :get, {event, slot}, _sent),
    do: {json(200, shown(event, RecurringEvents.occurrence(event, slot))), events}

  defp answer_occurrence(events, :delete, {event, slot}, _sent) do
    event = RecurringEvents.change_occurrence(event, slot, :cancelled)
    {no_content(), Map.put(events, event.id, event)}
  end

  defp answer_occurrence(events, :patch, {event, slot}, sent) do
    body = RecurringEvents.occurrence(event, slot).body
    changes = Map.take(fields(sent), [:start, :end, :body])
    changes = %{changes | body: Map.merge(body, changes.body)}
    event = RecurringEvents.change_occurrence(event, slot, changes)

    {json(200, shown(event, RecurringEvents.occurrence(event, slot))),
     Map.put(events, event.id, event)}
  end

  defp find(events, id) do
    with nil <- events[id],
         [_id, master_id, stamp] <- Regex.run(@occurrence, id),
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
    {timing, body} = Map.split(sent, ["start", "end", "recurrence"])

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

  defp put_recurrence(fields, nil), do: fields

  defp put_recurrence(fields, %{"pattern" => %{"type" => "daily"}, "range" => range} = recurrence) do
    limit =
      case range do
        %{"type" => "numbered", "numberOfOccurrences" => count} ->
          {:count, count}

        %{"type" => "endDate", "endDate" => date} ->
          {:until, date |> Date.from_iso8601!() |> DateTime.new!(~T[23:59:59])}
      end

    Map.merge(fields, %{recurrence: recurrence, limit: limit})
  end

  defp listed(%{recurrence: nil} = event), do: [master(event)]
  defp listed(event), do: [master(event) | event |> occurrences() |> Enum.map(&stub/1)]

  # An occurrence never changed on its own is listed by its identity and timing.
  defp stub(%{"type" => "occurrence"} = occurrence),
    do: Map.take(occurrence, ~w(id type seriesMasterId start end))

  defp stub(exception), do: exception

  defp occurrences(event),
    do: event |> RecurringEvents.occurrences() |> Enum.map(&shown(event, &1))

  defp master(event) do
    exceptions = event |> occurrences_changed() |> Enum.map(&shown(event, &1))

    cancelled =
      for {slot, :cancelled} <- event.exceptions,
          do: "OID.#{event.id}.#{slot |> DateTime.to_date() |> Date.to_iso8601()}"

    event.body
    |> Map.merge(timing(event))
    |> Map.merge(%{
      "id" => event.id,
      "iCalUId" => event.uid,
      "type" => if(event.recurrence, do: "seriesMaster", else: "singleInstance"),
      "recurrence" => event.recurrence,
      "exceptionOccurrences" => exceptions,
      "cancelledOccurrences" => cancelled
    })
  end

  defp occurrences_changed(%{recurrence: nil}), do: []

  defp occurrences_changed(event),
    do: event |> RecurringEvents.occurrences() |> Enum.filter(& &1.exception?)

  defp shown(event, occurrence) do
    stamp = Calendar.strftime(occurrence.slot, "%Y%m%dT%H%M%SZ")

    occurrence.body
    |> Map.merge(timing(occurrence))
    |> Map.merge(%{
      "id" => "occ-#{event.id}-#{stamp}",
      "iCalUId" => "#{event.uid}-#{Calendar.strftime(occurrence.slot, "%Y%m%d")}",
      "seriesMasterId" => event.id,
      "type" => if(occurrence.exception?, do: "exception", else: "occurrence"),
      "originalStart" => DateTime.to_iso8601(occurrence.slot)
    })
  end

  defp timing(%{start: from, end: to}) do
    %{
      "start" => time(from),
      "end" => time(to),
      "isAllDay" => false,
      "isOrganizer" => true,
      "originalStartTimeZone" => "UTC"
    }
  end

  defp time(at) do
    %{"dateTime" => at |> DateTime.to_naive() |> NaiveDateTime.to_iso8601(), "timeZone" => "UTC"}
  end

  defp no_content, do: {:ok, %Req.Response{status: 204, body: ""}}
  defp json(status, body), do: {:ok, %Req.Response{status: status, body: Jason.encode!(body)}}
end
