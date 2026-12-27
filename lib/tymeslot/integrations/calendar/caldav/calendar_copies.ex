defmodule Tymeslot.Integrations.Calendar.CalDAV.CalendarCopies do
  @moduledoc """
  Which of a CalDAV account's calendars the cached rows of an event stand for,
  when more than one of them holds a copy of it.

  Everybody invited to a meeting holds a copy of it with the same iCalendar
  UID, and the cache keeps one row per UID. So a host who shows both their own
  calendar and a colleague's has two copies and one row. That row is always one
  calendar's copy, whole: its content, its address and the calendar it is filed
  under come from the same read. A series is one resource, so its occurrences
  are one calendar's together: one the host took out of their own copy is not
  shown for standing in a colleague's.

  ## Whose copy

  The calendar a booking names comes first for the booking's own event, which
  has to be seen to disappear from there (`CalDAV.MissingBookings`). Then come
  the calendar new bookings are written to, and the others the sync reads in
  the order of `Selection.by_precedence/1`. A calendar takes an event from one
  that ranks below it, or that is no longer read, and leaves alone one a higher
  calendar holds. A calendar's rows are told by their address, which the last
  read to write them gave them, and only without one by their label.

  ## When a calendar loses its copy

  Most calendars are read as deltas, which say nothing about a copy that has
  not changed. So a calendar that was passed over is never heard of again, and
  once the one holding the event loses it, the others have to be asked
  (`CalendarCopies.Search`) and the event handed to the first that has it
  (`replace/3`). Its rows are rewritten rather than replaced, so they keep
  what Tymeslot stores about the event: its video, and the host's choice of
  its colour and of whether it blocks.

  A row with a queued change is not handed over: the change is addressed to the
  copy that is gone.
  """

  alias Tymeslot.Integrations.Calendar.CalDAV.CalendarCopies.Search
  alias Tymeslot.Integrations.Calendar.CalDAV.UrlBuilder
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarResourceQueries
  alias Tymeslot.Integrations.Calendar.Runtime.CalendarPathResolver
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Utils.UriUtils

  @enforce_keys [:integration, :ranks, :known]
  defstruct [:integration, :ranks, :known]

  @typedoc """
  The calendars whose events the integration's sync reads, each with its rank,
  the first being 0, and every calendar an address can be told to lie in, each
  as `UrlBuilder.comparable_href/1` spells it with its path.
  """
  @type t :: %__MODULE__{
          integration: CalendarIntegrationSchema.t(),
          ranks: %{String.t() => non_neg_integer()},
          known: [{String.t(), String.t()}]
        }

  @typedoc "By the UID of a booking's event, the calendar the booking names."
  @type booked :: %{String.t() => String.t()}

  @spec new(CalendarIntegrationSchema.t()) :: t()
  def new(%CalendarIntegrationSchema{} = integration) do
    paths = integration.calendar_paths || []
    listed = for entry <- integration.calendar_list || [], path = entry.path || entry.id, do: path

    %__MODULE__{
      integration: integration,
      ranks: ranks(integration, paths),
      # The spelling of a path the sync reads wins over that of the list.
      known: Enum.uniq_by(Enum.map(paths ++ listed, &{comparable_folder(&1), &1}), &elem(&1, 0))
    }
  end

  defp ranks(integration, paths) do
    read = paths -- ProviderCommon.caldav_free_busy_paths(integration)

    preferred =
      integration.calendar_list
      |> Selection.selected_calendars()
      |> Selection.by_precedence()
      |> Enum.map(&(&1.path || &1.id))

    [CalendarPathResolver.resolve(integration) | preferred]
    |> Enum.flat_map(fn path -> Enum.filter(read, &UriUtils.uri_safe_match?(&1, path)) end)
    |> Enum.concat(read)
    |> Enum.uniq()
    |> Enum.with_index()
    |> Map.new()
  end

  defp comparable_folder(path),
    do: (path |> UrlBuilder.comparable_href() |> String.trim_trailing("/")) <> "/"

  @doc "The UID of the resource `event` was read from: its series', or its own."
  @spec document_uid(CalendarEvent.t()) :: String.t()
  def document_uid(event) do
    case Sync.series_uid(event) do
      nil -> event.uid
      series_uid -> series_uid
    end
  end

  @doc """
  Those of `events`, just read, whose rows their calendar stands for. To be
  called in the transaction that writes them, under the integration cache lock.
  """
  @spec standing(t(), [CalendarEvent.t()]) :: [CalendarEvent.t()]
  def standing(%__MODULE__{ranks: ranks}, events) when map_size(ranks) < 2, do: events
  def standing(_copies, []), do: []

  def standing(copies, events) do
    documents = events |> Enum.map(&document_uid/1) |> Enum.uniq()
    holders = holders(copies, documents)
    booked = booked(copies, documents)
    source = &{document_uid(&1), calendar_of(copies, &1.provider_event_id)}

    passed_over =
      for {uid, calendar} <- MapSet.new(events, source),
          not first?(copies, booked, uid, calendar, Map.get(holders, uid, [])),
          into: MapSet.new(),
          do: {uid, calendar}

    Enum.reject(events, &(source.(&1) in passed_over))
  end

  # An address in no calendar the integration knows cannot be compared, and its
  # event is taken as it comes.
  defp first?(_copies, _booked, _uid, nil, _holders), do: true

  defp first?(copies, booked, uid, calendar, holders) do
    rank = rank(copies, booked, uid, calendar)
    Enum.all?(holders, &(&1 == calendar or rank < rank(copies, booked, uid, &1)))
  end

  defp holders(copies, documents) do
    copies.integration.id
    |> ProviderCalendarResourceQueries.list_document_rows(documents)
    |> Enum.group_by(& &1.document_uid, &holder(copies, &1))
  end

  # A row Tymeslot has written for a queued create has no address yet, and a
  # server may give addresses that lie in no calendar it listed.
  defp holder(copies, row) do
    calendar_of(copies, row.provider_event_id) || known_path(copies, row.provider_calendar_id)
  end

  @doc """
  The calendars that the bookings linked to the events `documents` name, among
  those the sync reads.
  """
  @spec booked(t(), [String.t()]) :: booked()
  def booked(copies, documents) do
    for {uid, meeting} <-
          ExternalCalendar.list_meetings_by_calendar_identifiers(copies.integration.id, documents),
        CancellationCheck.cancellable?(meeting),
        calendar = known_path(copies, meeting.calendar_path),
        is_map_key(copies.ranks, calendar),
        into: %{},
        do: {uid, calendar}
  end

  @doc """
  The rank of `calendar` for the event `uid`. A calendar the sync does not read
  ranks below every other, as an atom sorts after any number.
  """
  @spec rank(t(), booked(), String.t(), String.t() | nil) :: integer() | :unread
  def rank(copies, booked, uid, calendar) do
    if is_binary(calendar) and booked[uid] == calendar,
      do: -1,
      else: Map.get(copies.ranks, calendar, :unread)
  end

  @doc "The path of the calendar the address `href` lies in, or nil when it lies in none known."
  @spec calendar_of(t(), String.t() | nil) :: String.t() | nil
  def calendar_of(_copies, nil), do: nil

  def calendar_of(copies, href) do
    href = UrlBuilder.comparable_href(href)

    # Collections can nest, and the deepest is the one the event is in.
    copies.known
    |> Enum.filter(fn {folder, _path} -> String.starts_with?(href, folder) end)
    |> Enum.max_by(fn {folder, _path} -> byte_size(folder) end, fn -> {nil, nil} end)
    |> elem(1)
  end

  defp known_path(_copies, nil), do: nil

  defp known_path(copies, path) do
    folder = comparable_folder(path)
    Enum.find_value(copies.known, path, fn {known, path} -> known == folder && path end)
  end

  @doc """
  Caches `events`, those `standing/2` answered, files their rows under the
  calendar they were read from, and deletes the rows of the same events that
  only the copy they replace had.
  """
  @spec write(t(), [CalendarEvent.t()]) :: :ok | {:error, term()}
  def write(_copies, []), do: :ok

  def write(copies, events) do
    with {:ok, _count} <- Sync.upsert_cache(copies.integration, events) do
      rows = rows_of(copies, events)
      file(copies, events, rows)
      drop_displaced(copies, events, rows)
    end
  end

  defp rows_of(copies, events) do
    ProviderCalendarResourceQueries.list_document_rows(
      copies.integration.id,
      events |> Enum.map(&document_uid/1) |> Enum.uniq()
    )
  end

  # An event whose address lies in no known calendar leaves its row filed as it
  # is, and so does one whose row kept a queued change instead of taking it.
  defp file(copies, events, rows) do
    pending = pending_uids(rows)

    events
    |> Enum.reject(&(&1.uid in pending))
    |> Enum.group_by(&calendar_of(copies, &1.provider_event_id), & &1.uid)
    |> Map.delete(nil)
    |> Enum.each(fn {calendar, uids} ->
      ProviderCalendarLabelQueries.relabel(copies.integration.id, calendar, uids, [])
    end)
  end

  defp pending_uids(rows),
    do: for(%{synced?: false, uid: uid} <- rows, into: MapSet.new(), do: uid)

  # Within the window alone: what lies outside it is never read, so nothing
  # says that the new copy lacks it.
  defp drop_displaced(copies, events, rows) do
    arrived = MapSet.new(events, & &1.uid)
    calendars = Map.new(events, &{document_uid(&1), calendar_of(copies, &1.provider_event_id)})

    displaced =
      for row <- rows,
          row.synced? and row.uid not in arrived,
          calendars[row.document_uid] not in [nil, holder(copies, row)],
          into: MapSet.new(),
          do: row.uid

    if MapSet.size(displaced) > 0 do
      integration_id = copies.integration.id
      window = Sync.window()

      in_window =
        for {uid, _href} <-
              ProviderCalendarResourceQueries.list_refs_in_window(integration_id, window),
            uid in displaced,
            do: uid

      ProviderCalendarEventQueries.delete_by_uids(integration_id, in_window)
    end

    :ok
  end

  @doc """
  Takes the rows `uids` from the calendar that has lost their event: they pass
  to `copy`, the one another calendar holds (`CalendarCopies.Search`), or are
  deleted when there is none.
  """
  @spec replace(t(), [String.t()], Search.copy() | nil) :: :ok | {:error, term()}
  def replace(copies, uids, nil) do
    ProviderCalendarEventQueries.delete_by_uids(copies.integration.id, uids)
    :ok
  end

  def replace(copies, uids, {:copy, _path, events}) do
    pending = copies |> rows_of(events) |> pending_uids()
    handed = MapSet.new(events, & &1.uid)

    # The rows only the lost copy had, those outside the window included.
    replace(copies, Enum.filter(uids, &(&1 in pending or &1 not in handed)), nil)
    write(copies, events)
  end
end
