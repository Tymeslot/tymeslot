defmodule Tymeslot.Integrations.Calendar.Google.CalendarCopies do
  @moduledoc """
  Which of a Google integration's calendars a cached row stands for, when
  more than one of them holds a copy of the same meeting, over one sync run.

  The cache keeps one row per iCalendar UID, and every attendee's copy of a
  meeting carries the meeting's UID: the account's own copy and the one in a
  colleague's calendar it shows are one row. So a row is always one
  calendar's copy, whole: its content, its event id and the calendar it is
  filed under come from the same read.

  Which calendar's copy follows a fixed precedence: the booking calendar's,
  then the other selected calendars', those that block availability before
  those that do not (the cached reads of busy time take in only rows filed
  under a blocking calendar, `AvailabilityView.rules/1`), and within each the
  account's own before those other people share with it. A booking calendar
  the owner does not show comes last, so it never hides a meeting a shown
  calendar holds. A calendar takes a row from one that ranks below it, or
  that is no longer selected, and leaves alone one a higher calendar holds.

  A calendar holds its rows until it is seen to have lost them in this run:

    * the booking calendar's delta cancelled the event (`release/2`); or
    * a complete listing of the calendar (`listed/2`) did not return it, so
      nothing has written the row since the run began.

  A calendar Google refuses to list cannot show it lost anything, yet its
  rows would stand still for as long as the refusal lasts. So another
  calendar holding a copy takes them too (`refused/2`), unless that would
  stop the meeting blocking its time.

  Such a row is taken by the next calendar whose listing returns a copy, and
  keeps what Tymeslot stores about the event (its video, the owner's choice
  of whether it blocks). One nobody took is deleted: by `drop_released/1`
  for a cancellation, by `Google.CacheSweep` for a listing.

  Every selected calendar but the booking calendar is listed in full on each
  run, so none of this needs recording between runs. The booking calendar
  is mostly read as a delta, which says nothing of an unchanged event it
  holds; the sync lists it in full before a sweep would delete another
  calendar's row, or a calendar with rows that is gone is de-selected
  (`Google.SyncCycle`). A calendar that stops being used outside a sync leaves
  its rows to a requested one (`Google.CopyHandover`).
  """

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarLabelQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarSweepQueries
  alias Tymeslot.Integrations.Calendar.ReadRefusal.Reads
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.SeriesRules
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Integrations.Calendar.SyncReconciliation
  alias Tymeslot.Repo

  # The name Google answers to for the account's default calendar, which the
  # calendar list names by its address.
  @primary_alias "primary"

  @enforce_keys [:integration, :started_at, :ranks, :blocking]
  defstruct [
    :integration,
    :started_at,
    :ranks,
    :blocking,
    listed: MapSet.new(),
    refused: MapSet.new(),
    released: MapSet.new()
  ]

  @typedoc "What one sync run knows of the calendars' copies so far."
  @type t :: %__MODULE__{
          integration: CalendarIntegrationSchema.t(),
          started_at: DateTime.t(),
          ranks: %{String.t() => non_neg_integer()},
          blocking: MapSet.t(String.t()),
          listed: MapSet.t(String.t()),
          refused: MapSet.t(String.t()),
          released: MapSet.t(String.t())
        }

  @doc """
  The copies of `integration`'s calendars as a run begun at `started_at`
  finds them. `started_at` is taken before anything is read from Google.
  """
  @spec new(CalendarIntegrationSchema.t(), DateTime.t()) :: t()
  def new(%CalendarIntegrationSchema{} = integration, %DateTime{} = started_at) do
    %__MODULE__{
      integration: integration,
      started_at: started_at,
      ranks: ranks(integration),
      blocking: blocking(integration)
    }
  end

  defp blocking(integration) do
    integration.calendar_list
    |> Selection.selected_calendars()
    |> Enum.filter(& &1.blocks_availability)
    |> MapSet.new(& &1.id)
  end

  defp ranks(integration) do
    booking = canonical_id(integration, Defaults.booking_calendar_id(integration))
    others = Enum.reject(secondary_calendar_ids(integration), &(&1 == booking))
    selected = integration.calendar_list |> Selection.selected_calendars() |> Enum.map(& &1.id)

    ordered = if booking in selected, do: [booking | others], else: others ++ [booking]

    ordered |> Enum.with_index() |> Map.new()
  end

  @doc """
  The selected calendars other than the booking calendar, in order of
  precedence (see the moduledoc).
  """
  @spec secondary_calendar_ids(CalendarIntegrationSchema.t()) :: [String.t()]
  def secondary_calendar_ids(integration) do
    booking_id = Defaults.booking_calendar_id(integration)

    integration.calendar_list
    |> Selection.selected_calendars()
    |> Enum.reject(&(&1.id == booking_id))
    |> Enum.sort_by(&{not &1.blocks_availability, not CalendarEntry.own?(&1)})
    |> Enum.map(& &1.id)
  end

  @doc """
  Whether two calendar ids name the same calendar of the integration, given
  that `"primary"` names the account's default calendar.
  """
  @spec same_calendar?(CalendarIntegrationSchema.t(), String.t(), String.t()) :: boolean()
  def same_calendar?(integration, one, other),
    do: canonical_id(integration, one) == canonical_id(integration, other)

  defp canonical_id(integration, @primary_alias),
    do: Defaults.primary_id(integration.calendar_list) || @primary_alias

  defp canonical_id(_integration, calendar_id), do: calendar_id

  @doc """
  The ids rows of `calendar_id` may be filed under: its own, and for the
  account's default calendar `"primary"` too, which rows not written since
  they were filed under it still carry.
  """
  @spec labels(CalendarIntegrationSchema.t(), String.t()) :: [String.t()]
  def labels(integration, calendar_id) do
    if same_calendar?(integration, calendar_id, @primary_alias),
      do: Enum.uniq([canonical_id(integration, calendar_id), @primary_alias]),
      else: [calendar_id]
  end

  @doc "Records that a complete listing of `calendar_id` has been read and cached."
  @spec listed(t(), String.t()) :: t()
  def listed(%__MODULE__{} = copies, calendar_id) do
    id = canonical_id(copies.integration, calendar_id)
    %{copies | listed: MapSet.put(copies.listed, id)}
  end

  @doc "Records that Google refused this run a listing of `calendar_id`."
  @spec refused(t(), String.t()) :: t()
  def refused(%__MODULE__{} = copies, calendar_id) do
    id = canonical_id(copies.integration, calendar_id)
    %{copies | refused: MapSet.put(copies.refused, id)}
  end

  @doc "Whether a complete listing of `calendar_id` has been read in this run."
  @spec listed?(t(), String.t()) :: boolean()
  def listed?(%__MODULE__{} = copies, calendar_id),
    do: MapSet.member?(copies.listed, canonical_id(copies.integration, calendar_id))

  @doc """
  What this run learnt of the calendars `calendar_ids`, for `ReadRefusal`: one
  neither listed nor refused, as the run ended first or on it, was not answered
  for.
  """
  @spec reads(t(), [String.t()]) :: Reads.t()
  def reads(%__MODULE__{integration: integration} = copies, calendar_ids) do
    {refused, others} =
      Enum.split_with(calendar_ids, &(canonical_id(integration, &1) in copies.refused))

    %Reads{refused: refused, unanswered: Enum.reject(others, &listed?(copies, &1))}
  end

  @doc """
  Records that the booking calendar no longer holds the events `refs`, which
  its delta reports cancelled: the rows filed under it, or under a calendar
  no longer selected, that they name are another calendar's to take. A row
  filed under another selected calendar is that calendar's copy, and stays.
  """
  @spec release(t(), [SyncReconciliation.deletion_ref()]) :: t()
  def release(%__MODULE__{} = copies, refs) do
    %{integration: integration, ranks: ranks} = copies
    booking = canonical_id(integration, Defaults.booking_calendar_id(integration))
    event_ids = for %{provider_event_id: id} when is_binary(id) <- refs, do: id
    uids = for %{uid: uid} when is_binary(uid) <- refs, do: uid

    released =
      for {uid, label, _event_id} <-
            ProviderCalendarLabelQueries.filed_matching(integration.id, event_ids, uids),
          holder = canonical_id(integration, label),
          holder == booking or not Map.has_key?(ranks, holder),
          do: uid

    %{copies | released: Enum.into(released, copies.released)}
  end

  @doc """
  Writes to the cache the copies of `events`, read from `calendar_id`, whose
  rows that calendar stands for (see the moduledoc), and files them under
  it. Answers the events written.

  Deciding, writing and filing run as one, under the integration cache lock,
  so no other writer changes a row's holder in between.
  """
  @spec write(t(), String.t(), [CalendarEvent.t()]) ::
          {:ok, [CalendarEvent.t()]} | {:error, term()}
  def write(_copies, _calendar_id, []), do: {:ok, []}

  def write(%__MODULE__{integration: integration} = copies, calendar_id, events) do
    calendar = canonical_id(integration, calendar_id)

    IntegrationCacheQueries.under_lock(integration.id, fn ->
      filed = ProviderCalendarLabelQueries.filed_since(integration.id, Enum.map(events, & &1.uid))
      written = Enum.filter(events, &stands_for?(copies, calendar, &1.uid, filed[&1.uid]))

      case Sync.upsert_cache(integration, written) do
        {:ok, _count} ->
          uids = Enum.map(written, & &1.uid)
          ProviderCalendarLabelQueries.relabel(integration.id, calendar, uids, [])
          written

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  defp stands_for?(_copies, _calendar, _uid, nil), do: true

  # A row written since the run began is one its holder has just been seen to
  # hold, or one the grid has just written, so a lower calendar leaves it.
  defp stands_for?(copies, calendar, uid, {label, written_at}) do
    holder = canonical_id(copies.integration, label)
    rank = Map.get(copies.ranks, holder)

    is_nil(rank) or rank >= Map.fetch!(copies.ranks, calendar) or
      (DateTime.before?(written_at, copies.started_at) and
         (lost?(copies, holder, uid) or stands_in?(copies, calendar, holder)))
  end

  defp lost?(copies, holder, uid),
    do: MapSet.member?(copies.released, uid) or MapSet.member?(copies.listed, holder)

  defp stands_in?(copies, calendar, holder) do
    MapSet.member?(copies.refused, holder) and
      (MapSet.member?(copies.blocking, calendar) or not MapSet.member?(copies.blocking, holder))
  end

  @doc """
  Deletes the rows `release/2` recorded that no calendar has written since
  the run began: no selected calendar is known to hold their events. Meetings
  are not reconciled (`Google.CancelledBookings`).
  """
  @spec drop_released(t()) :: :ok
  def drop_released(%__MODULE__{integration: integration} = copies) do
    uids = MapSet.to_list(copies.released)

    case ProviderCalendarSweepQueries.delete_unwritten(integration.id, uids, copies.started_at) do
      [] ->
        :ok

      dropped ->
        SeriesRules.forget_orphans(integration.id)
        Sync.invalidate_cache_for_user(integration)
        SyncBroadcast.broadcast_cache_update(integration.user_id, dropped)
    end
  end
end
