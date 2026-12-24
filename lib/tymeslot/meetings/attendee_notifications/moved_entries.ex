defmodule Tymeslot.Meetings.AttendeeNotifications.MovedEntries do
  @moduledoc """
  Carries the entries the guests of an event hold across a move to another
  calendar, which files the event, or the whole series, under a new UID.

  The guests' calendars match an email to an entry by its UID, so an email
  sent under the new one would add a second entry and leave the first where
  it was. The record (`Tymeslot.Meetings.AttendeeNotifications.SeriesEntries`)
  keeps the UID and the SEQUENCE they hold, and is moved to where the event
  is filed now. It is kept apart from the cached row, which a sync may delete
  and rebuild.

  `held/2` reads the entries while the original's rows are still cached, and
  `carry_event/2` or `carry_series/3` moves them once the original is gone.
  The caller carries nothing for an original left behind on its calendar,
  which still has its guests' entry, and `held/2` finds none for an event
  someone else organises, whose guests Tymeslot never emails. Outlook does
  email the guests itself about the original's end and the copy, but that is
  about an entry of its own: the attachments Tymeslot sends have their UIDs
  under Tymeslot's domain (`Tymeslot.Meetings.CalendarText.IcsGenerator`).
  """

  alias Tymeslot.Integrations.Calendar.Recurrence.Occurrence
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity

  @typedoc "The event the entries were read for, as it was cached, and the entries."
  @opaque t :: %{event: map(), entries: [SeriesIdentity.entry()]}

  @typedoc "The event on its new calendar, as its cached row there identifies it."
  @type moved_event :: %{
          required(:calendar_integration_id) => pos_integer(),
          required(:provider) => String.t(),
          required(:uid) => String.t(),
          required(:provider_event_id) => String.t() | nil,
          optional(atom()) => term()
        }

  @doc """
  The entries the guests of `event`, or of the series it belongs to, hold,
  for a move the user `user_id` makes.
  """
  @spec held(map(), pos_integer()) :: t()
  def held(event, user_id) do
    row = Occurrence.cached_row(event)
    entries = if carried?(row, user_id), do: SeriesIdentity.held_entries(row), else: []

    %{event: row, entries: Enum.map(entries, &Map.put(&1, :sequence, &1.sent_sequence))}
  end

  defp carried?(row, user_id) do
    Recipients.organised_by?(row, user_id) and
      (row.attendees not in [nil, []] or SeriesEntries.recorded(row) != [])
  end

  @doc "Files the entry `held` read for a single event under `moved`."
  @spec carry_event(t(), moved_event()) :: :ok
  def carry_event(%{entries: []}, _moved), do: :ok

  def carry_event(%{event: event, entries: entries}, moved) do
    filed_uid = SeriesIdentity.filed_uid(moved)
    SeriesEntries.move(event, moved, Enum.map(entries, &Map.put(&1, :filed_uid, filed_uid)))
  end

  @doc """
  Files the entries `held` read for a series under the series `written` to
  the integration `integration_id`: its iCalendar UID, `:uid`, and its
  master's id or its resource's href, `:id`. An occurrence is filed under its
  series' UID and a stamp of its slot, which a copy of the series keeps.

  Outlook files each occurrence under a UID of its own, which the copy's
  cannot be told from here. An entry for one that was emailed about on its own
  still changes with an email about every occurrence, but not with one about
  that occurrence alone.
  """
  @spec carry_series(t(), pos_integer(), %{
          required(:uid) => String.t(),
          required(:id) => String.t(),
          optional(atom()) => term()
        }) :: :ok
  def carry_series(%{entries: []}, _integration_id, _written), do: :ok

  def carry_series(%{event: event, entries: entries}, integration_id, written) do
    {:ok, {kind, id}} = Occurrence.series_address(event)

    # A move within one Google account keeps the series' id and UID.
    if {event.calendar_integration_id, id} == {integration_id, written.id} do
      :ok
    else
      series_uid = series_uid(event)

      SeriesEntries.move(
        event,
        {integration_id, {kind, written.id}},
        Enum.map(entries, &refile(&1, series_uid, written.uid))
      )
    end
  end

  # A row that names no series apart from itself is the series' own.
  defp series_uid(%{recurring_event_id: master_id} = event) do
    SeriesIdentity.series_uid(event) || if(master_id in [nil, ""], do: event.uid)
  end

  defp refile(entry, nil, _new_uid), do: entry

  defp refile(%{filed_uid: filed} = entry, series_uid, new_uid) do
    if filed == series_uid or String.starts_with?(filed, series_uid <> "_"),
      do: %{entry | filed_uid: String.replace_prefix(filed, series_uid, new_uid)},
      else: entry
  end
end
