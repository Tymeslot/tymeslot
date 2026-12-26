defmodule Tymeslot.Integrations.Calendar.CalDAV.CalendarCopies.Search do
  @moduledoc """
  Asks the other calendars a CalDAV sync reads for the events one of them has
  lost, so that an event another still holds keeps its cached row
  (`CalDAV.CalendarCopies.replace/3`).

  Only calendars the host shows are asked, since a row filed under any other
  would not be seen. Whether a booking's event is anywhere in the account is
  another question, which `CalDAV.MissingBookings` asks.

  Up to `@searched_one_by_one` events are looked for by their UID, a small
  request for each and each calendar. For more, every calendar is listed once
  instead, which costs the same however many have gone.

  A calendar that gives no answer to go by (it fails, its answer is too large or
  cannot be read, or this node is busy) leaves open whether it holds the event.
  The row is then kept for a later sync to ask again, but not for ever: once it
  has been recorded missing for `MissingBookings.settle_seconds/0` it goes, so
  a calendar that never answers holds up a deletion for one more sync. Should
  the calendar hold the event after all, its next full listing brings it back.
  One the server refuses to have read has no events to show, and counts as
  holding none.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.BookedEvent
  alias Tymeslot.Integrations.Calendar.CalDAV.CalendarCopies
  alias Tymeslot.Integrations.Calendar.CalDAV.EventProcessor
  alias Tymeslot.Integrations.Calendar.CalDAV.Events
  alias Tymeslot.Integrations.Calendar.CalDAV.MissingBookings
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.LargeReads
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarResourceQueries
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.UnreadEvents
  alias Tymeslot.Integrations.Shared.FailureLevel

  @searched_one_by_one 20

  # How long the calendars may go on being asked, after which a request already
  # sent is still waited for.
  @budget_ms :timer.minutes(1)

  @typedoc "The events of a document as the calendar at the path holds it."
  @type copy :: {:copy, String.t(), [CalendarEvent.t()]}

  @typedoc """
  By the uid of a cached row whose calendar has lost its event: the copy another
  calendar holds, or `:unanswered` when one did not say and the row is to be kept
  for now. A row none of them has a copy for has no entry, or nil.
  """
  @type found :: %{optional(String.t()) => copy() | :unanswered | nil}

  @doc """
  Looks in the other calendars for the events of the rows `refs`
  (`MissingBookings.with_series/3`), which their own calendar has lost.
  `context` is what the sync's events are normalised in. Calls the server, so
  never to be called inside a transaction.

  An occurrence of a series its calendar still holds is not looked for: the
  series is that calendar's as a whole.
  """
  @spec run(CalendarCopies.t(), [MissingBookings.ref()], map()) :: found()
  def run(_copies, [], _context), do: %{}
  def run(%{ranks: ranks}, _refs, _context) when map_size(ranks) < 2, do: %{}

  def run(copies, refs, context) do
    lost = lost_documents(copies, refs)
    documents = Map.keys(lost)

    # Every row in one call was lost by the same calendar.
    holding =
      copies.integration.id
      |> ProviderCalendarResourceQueries.list_document_rows(documents)
      |> MapSet.new(&CalendarCopies.calendar_of(copies, &1.provider_event_id))

    others =
      copies.ranks
      |> Enum.sort_by(fn {_path, rank} -> rank end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.reject(&(&1 in holding))

    copies
    |> ask(others, documents, context)
    |> settle(copies, lost)
  end

  defp lost_documents(copies, refs) do
    series =
      ProviderCalendarResourceQueries.series_uids(
        copies.integration.id,
        Enum.map(refs, & &1.uid)
      )

    refs
    |> Enum.group_by(
      fn ref -> ref[:series_uid] || if(not is_map_key(series, ref.uid), do: ref.uid) end,
      & &1.uid
    )
    |> Map.delete(nil)
  end

  defp ask(_copies, _others, [], _context), do: []

  defp ask(copies, others, documents, context) do
    client = BookedEvent.search_client(copies.integration)
    deadline = Clock.monotonic_ms() + @budget_ms

    for path <- others do
      # What cannot be read there is noted by that calendar's own sync, not for
      # the one being synced: an answer in this shape is remembered for neither.
      UnreadEvents.tracking(copies.integration, path, :delta, fn ->
        {:asked, path, answer(copies.integration, client, path, documents, context, deadline)}
      end)
    end
  end

  # The events of `documents` in the calendar at `path`, by document.
  defp answer(integration, client, path, documents, context, deadline) do
    context = %{
      context
      | provider_calendar_id: path,
        synced_at: DateTime.utc_now(:microsecond)
    }

    with {:ok, raw_events} <- read(client, path, documents, deadline),
         {:ok, events, _invalid_hrefs} <-
           LargeReads.run(raw_events, fn ->
             EventProcessor.normalise_listing(raw_events, context)
           end) do
      {:ok, Enum.group_by(events, &CalendarCopies.document_uid/1)}
    else
      {:error, reason} ->
        Logger.log(
          FailureLevel.of(reason),
          "Could not ask a CalDAV calendar for its copy of an event",
          calendar_integration_id: integration.id,
          calendar_path: path,
          error: LogFormat.reason(reason)
        )

        if refused?(reason), do: {:ok, %{}}, else: :unanswered
    end
  end

  # Whether the server refused to have the calendar read, rather than giving
  # no answer that could be used.
  defp refused?(reason) when reason in [:forbidden, :not_found, :method_not_allowed], do: true
  defp refused?({:unexpected_status, status}), do: status in 400..499
  defp refused?(_reason), do: false

  defp read(client, path, documents, deadline)
       when length(documents) > @searched_one_by_one do
    if BookedEvent.before?(deadline) do
      {start_time, end_time} = Sync.window()

      with {:ok, %{events: events}} <-
             Events.fetch_listing(client, path, start_time, end_time, quiet: true),
           do: {:ok, Enum.filter(events, &(&1.uid in documents))}
    else
      {:error, :out_of_time}
    end
  end

  # The first failure ends it: the calendar would most likely fail them all.
  defp read(client, path, documents, deadline) do
    Enum.reduce_while(documents, {:ok, []}, fn uid, {:ok, read} ->
      with true <- BookedEvent.before?(deadline),
           {:ok, events} <- Events.find_calendar_event(client, path, uid) do
        {:cont, {:ok, events ++ read}}
      else
        false -> {:halt, {:error, :out_of_time}}
        {:error, :not_found} -> {:cont, {:ok, read}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp settle([], _copies, _lost), do: %{}

  defp settle(asked, copies, lost) do
    booked = CalendarCopies.booked(copies, Map.keys(lost))
    unanswered? = Enum.any?(asked, &match?({:asked, _path, :unanswered}, &1))

    for {document_uid, uids} <- lost,
        answer =
          copy(asked, copies, booked, document_uid) ||
            if(unanswered? and not waited?(copies.integration, uids), do: :unanswered),
        uid <- uids,
        into: %{},
        do: {uid, answer}
  end

  defp copy(asked, copies, booked, document_uid) do
    held =
      for {:asked, path, {:ok, %{^document_uid => events}}} <- asked, do: {:copy, path, events}

    Enum.min_by(
      held,
      fn {:copy, path, _events} -> CalendarCopies.rank(copies, booked, document_uid, path) end,
      fn -> nil end
    )
  end

  # Whether an earlier sync has already kept the rows for this.
  defp waited?(integration, uids) do
    cutoff = DateTime.add(Clock.utc_now(), -MissingBookings.settle_seconds(), :second)

    case ProviderCalendarEventQueries.min_missing_since_for_uids(integration.id, uids) do
      nil -> false
      missing_since -> DateTime.before?(missing_since, cutoff)
    end
  end
end
