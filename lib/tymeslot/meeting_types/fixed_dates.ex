defmodule Tymeslot.MeetingTypes.FixedDates do
  @moduledoc """
  Fixed dates: a meeting type that offers dates its host chose, rather than
  the slots its availability schedule produces. One setting, two shapes,
  decided by whether the type is a group type:

    * a group type offers **sessions** (`sessions?/1`): a webinar, a
      training or a class that takes place on given dates fills each date
      up to the type's participant limit and is over once the last date has
      passed. The sessions are the type's planned group meetings
      (`Tymeslot.Meetings.PlannedSessions`), on the host's calendar from the
      moment they are planned.
    * a one-to-one type offers **offered times** (`offered_times?/1`): the
      exact starts the host listed (`Tymeslot.MeetingTypes.OfferedTimes`).
      They are not meetings; they replace the weekly schedule as the source
      of the type's starts, and every other booking rule still applies.

  This module holds the rules about the type.
  """

  use Gettext, backend: TymeslotWeb.Gettext
  import Ecto.Changeset

  alias Tymeslot.Availability.SessionSlots
  alias Tymeslot.Meetings.MeetingConflictQueries
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes.MeetingTypeQueries
  alias Tymeslot.MeetingTypes.OfferedTimes
  alias Tymeslot.MeetingTypes.SeriesSettings

  @doc "Whether `meeting_type` offers planned sessions: a group type with fixed dates."
  @spec sessions?(map() | nil) :: boolean()
  def sessions?(%{fixed_dates: true, max_participants: max}) when is_integer(max) and max > 1,
    do: true

  def sessions?(_meeting_type), do: false

  @doc """
  Whether `meeting_type` offers the exact times its host listed: a
  one-to-one type with fixed dates.
  """
  @spec offered_times?(map() | nil) :: boolean()
  def offered_times?(%{fixed_dates: true} = meeting_type),
    do: Map.get(meeting_type, :max_participants) in [nil, 1]

  def offered_times?(_meeting_type), do: false

  @doc """
  `meeting_types` without the fixed-date ones nobody can book any more: a
  group type whose sessions have all passed, closed registration or filled
  up, a package any one of whose sessions has, and a one-to-one type with
  no offered time a booker can pick now
  (`Tymeslot.MeetingTypes.OfferedTimes.next_by_type/2`). Such a type is
  left off the public booking page, as an inactive one is. A group type's
  direct link still says why it cannot be booked; a one-to-one type's leads
  to the booking page, saying it has no times open (`open_for_booking?/1`).
  """
  @spec reject_unbookable([map()]) :: [map()]
  def reject_unbookable(meeting_types) do
    open_ids =
      meeting_types
      |> Enum.filter(&sessions?/1)
      |> SessionSlots.open_type_ids()

    offering_ids =
      meeting_types
      |> Enum.filter(&offered_times?/1)
      |> OfferedTimes.next_by_type()
      |> Enum.flat_map(fn {id, next} -> if next, do: [id], else: [] end)
      |> MapSet.new()

    Enum.reject(meeting_types, fn type ->
      (sessions?(type) and not MapSet.member?(open_ids, type.id)) or
        (offered_times?(type) and not MapSet.member?(offering_ids, type.id))
    end)
  end

  @doc """
  Whether `meeting_type` has something left to book, as `reject_unbookable/1`
  judges it: false only for a fixed-date type with no session open for
  sign-up, or no offered time a booker can pick now.
  """
  @spec open_for_booking?(map()) :: boolean()
  def open_for_booking?(meeting_type), do: reject_unbookable([meeting_type]) != []

  @doc """
  Refuses an update that would stop `meeting_type` offering its planned
  sessions (fixed dates or group bookings turned off) while it still has
  upcoming ones: they would stay on the calendar and in people's diaries
  with nothing left to manage them from. The host cancels the dates first.
  """
  @spec check_sessions_kept(map(), Ecto.Changeset.t()) :: :ok | {:error, Ecto.Changeset.t()}
  def check_sessions_kept(meeting_type, changeset) do
    if sessions?(meeting_type) and not sessions?(apply_changes(changeset)) and
         PlannedSessions.upcoming(meeting_type) != [] do
      {:error,
       add_error(
         changeset,
         :fixed_dates,
         dgettext_noop("errors", "cancel the planned dates before turning fixed dates off")
       )}
    else
      :ok
    end
  end

  @doc """
  Refuses an update that would change whether `meeting_type`'s dates are
  booked as one package, either way, while anyone is booked on them
  (`Tymeslot.Meetings.PackageDates.booked?/2`): they booked one date, or
  every date, and the change would leave them with something else.

  The caller's `meeting_type` may be older than the stored one (a form open
  in a second tab), so an update of anything that decides it is judged
  against the type as stored, under the organiser's schedule lock, which
  every booking takes too. Call this in the transaction of the update,
  before it writes.
  """
  @spec check_package_kept(map(), Ecto.Changeset.t()) :: :ok | {:error, Ecto.Changeset.t()}
  def check_package_kept(meeting_type, changeset) do
    if decides_package?(meeting_type, changeset) and
         changes_booked_package?(meeting_type, changeset) do
      {:error,
       add_error(
         changeset,
         :series_mode,
         dgettext_noop(
           "errors",
           "People are booked on these dates, so how they are booked cannot be changed."
         )
       )}
    else
      :ok
    end
  end

  defp decides_package?(meeting_type, changeset) do
    changed?(changeset, :series_mode) or changed?(changeset, :fixed_dates) or
      group?(meeting_type) != group?(apply_changes(changeset))
  end

  # The update writes its changes onto the stored row, whatever else the
  # caller's copy says.
  defp changes_booked_package?(meeting_type, changeset) do
    :ok = MeetingConflictQueries.lock_organizer_schedule(meeting_type.user_id)

    case MeetingTypeQueries.get_meeting_type(meeting_type.id, meeting_type.user_id) do
      nil ->
        false

      stored ->
        booked_whole?(stored) != booked_whole?(struct!(stored, changeset.changes)) and
          PackageDates.booked?(stored)
    end
  end

  defp booked_whole?(meeting_type),
    do: SeriesSettings.package?(meeting_type) and sessions?(meeting_type)

  @doc """
  Refuses an update that would make a one-to-one type with upcoming offered
  times a group type: its times would silently turn into nothing, since a
  group type with fixed dates offers sessions instead. The host removes the
  times first. That holds with fixed dates off too, or turning them off,
  then group bookings on, then fixed dates on again would bury the times
  under sessions. Turning fixed dates off on its own is allowed: the times
  are simply unused until it is turned on again.
  """
  @spec check_offered_times_kept(map(), Ecto.Changeset.t()) ::
          :ok | {:error, Ecto.Changeset.t()}
  def check_offered_times_kept(meeting_type, changeset) do
    updated = apply_changes(changeset)

    if not group?(meeting_type) and group?(updated) and
         OfferedTimes.upcoming(meeting_type) != [] do
      {:error,
       add_error(
         changeset,
         :max_participants,
         dgettext_noop("errors", "remove the offered times before turning group bookings on")
       )}
    else
      :ok
    end
  end

  defp group?(%{max_participants: max}) when is_integer(max) and max > 1, do: true
  defp group?(_meeting_type), do: false
end
