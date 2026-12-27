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
  alias Tymeslot.Validation.Constraints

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
  Whether a planned session of `meeting_type` may last `minutes`: any length
  a meeting type may have, or the type's own duration as it stands, since one
  saved before the step applied may be off it. `meeting_type` is nil for a
  session whose type is gone.
  """
  @spec check_session_length(term(), map() | nil) :: :ok | {:error, :invalid_duration}
  def check_session_length(minutes, %{duration_minutes: minutes}), do: :ok

  def check_session_length(minutes, _meeting_type) do
    if is_integer(minutes) and minutes in Constraints.duration_minutes_range() and
         rem(minutes, Constraints.duration_step_minutes()) == 0,
       do: :ok,
       else: {:error, :invalid_duration}
  end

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
  The type an update must be judged against: `meeting_type` itself, or, when
  `changeset` changes anything that decides how its dates are booked, the type
  as stored, read under the organiser's schedule lock.

  The caller's `meeting_type` may be older than the stored one (a form open in
  a second tab), and the update writes its changes onto the stored row,
  whatever else the caller's copy says. Every booking and every new date takes
  the same lock, so neither can land between the checks and the write. Call
  this in the transaction of the update, before the checks below.
  """
  @spec lock_stored(map(), Ecto.Changeset.t()) :: map()
  def lock_stored(meeting_type, changeset) do
    if Enum.any?(SeriesSettings.conflict_fields(), &changed?(changeset, &1)) do
      :ok = MeetingConflictQueries.lock_organizer_schedule(meeting_type.user_id)

      MeetingTypeQueries.get_meeting_type(meeting_type.id, meeting_type.user_id) || meeting_type
    else
      meeting_type
    end
  end

  # The stored row once the update is written.
  defp updated(stored, changeset), do: struct!(stored, changeset.changes)

  @doc """
  Refuses an update that is sound for the caller's copy of the type but would
  leave the stored one with a series its other settings rule out
  (`SeriesSettings.conflicts/1`), which nobody could book: a package made one
  in another tab, say, asked here to have emails confirmed.

  `stored` is `lock_stored/2`'s answer, as for the checks below.
  """
  @spec check_series_settings(map(), Ecto.Changeset.t()) :: :ok | {:error, Ecto.Changeset.t()}
  def check_series_settings(_stored, %{valid?: false}), do: :ok

  def check_series_settings(stored, changeset) do
    case SeriesSettings.add_conflicts(changeset, updated(stored, changeset)) do
      %{valid?: true} -> :ok
      refused -> {:error, refused}
    end
  end

  @doc """
  Refuses an update that would stop the type offering its planned sessions
  (fixed dates or group bookings turned off) while it still has upcoming
  ones: they would stay on the calendar and in people's diaries with nothing
  left to manage them from. The host cancels the dates first.
  """
  @spec check_sessions_kept(map(), Ecto.Changeset.t()) :: :ok | {:error, Ecto.Changeset.t()}
  def check_sessions_kept(stored, changeset) do
    if sessions?(stored) and not sessions?(updated(stored, changeset)) and
         PlannedSessions.upcoming(stored) != [] do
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
  Refuses an update that would change whether the type's dates are booked as
  one package, either way, while anyone is booked on them
  (`Tymeslot.Meetings.PackageDates.booked?/2`): they booked one date, or
  every date, and the change would leave them with something else.
  """
  @spec check_package_kept(map(), Ecto.Changeset.t()) :: :ok | {:error, Ecto.Changeset.t()}
  def check_package_kept(stored, changeset) do
    if booked_whole?(stored) != booked_whole?(updated(stored, changeset)) and
         PackageDates.booked?(stored) do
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
  def check_offered_times_kept(stored, changeset) do
    if not group?(stored) and group?(updated(stored, changeset)) and
         OfferedTimes.upcoming(stored) != [] do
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
