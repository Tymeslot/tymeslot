defmodule Tymeslot.Bookings.Errors do
  @moduledoc """
  Shared semantic error vocabulary for the booking domain.

  `Tymeslot.Bookings.Create` and `Tymeslot.Bookings.Reschedule` classify
  every known failure reason into one of these atoms rather than a display
  string, so callers can dispatch on an error's identity (e.g. bounce the
  booker back to the schedule step on `:slot_taken`) without depending on
  copy text. Rendering an atom to user-facing copy is entirely the web
  layer's responsibility — see
  `TymeslotWeb.Live.Scheduling.Handlers.BookingErrorMessage`.

  The refusals `Tymeslot.Bookings.Policy` and `Tymeslot.Bookings.Validation`
  give for a meeting or a booking time (`refusal/0`) are already semantic, and
  pass through unchanged.
  """

  alias Tymeslot.Bookings.Refusal
  alias Tymeslot.BookingSeries.Occurrence
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Integrations.Calendar

  require Refusal

  @typedoc "A refusal decided by the booking rules (`Tymeslot.Bookings.Refusal`)."
  @type refusal :: Refusal.t()

  @typedoc "Semantic booking error atoms shared across the booking domain."
  @type classified_error ::
          :meeting_type_inactive
          | :meeting_type_not_found
          | :slot_taken
          | :session_length_changed
          | :availability_unverifiable
          | :host_calendar_disconnected
          | :booking_limit_reached
          | :organizer_required
          | :booking_failed
          | :payments_unavailable
          | :host_not_found
          | :custom_field_errors
          | :checkout_failed
          | :meeting_not_found
          | :failed_to_update_meeting
          | :invitation_required
          | :invitation_unavailable
          | :series_not_offered
          | :series_required
          | :overlapping_starts
          | :invalid_count
          | :package_changed
          | :package_only
          | :part_of_package
          | :guests_not_allowed_on_series
          | :guests_over_sending_limit
          | {:occurrences_unavailable, [Occurrence.t()]}
          | refusal()

  # Table rather than a clause ladder: every entry is the same behaviour over
  # varying data, so the mapping is the whole content. `:availability_unverifiable`
  # (and the calendar fetch failures behind it, as the booking page meets them)
  # stays its own outcome: the organiser's busy set could not be read, so the
  # booking is still refused, but every other time would be refused the same
  # way, and "pick another slot" would send the booker round them all. They
  # are told to try again later instead. `:time_conflict` and `:slot_unavailable`
  # both describe the same lost-race outcome and collapse to `:slot_taken`;
  # `:host_not_found`/`:host_missing` and `:meeting_type_not_found`/
  # `:meeting_type_missing` are likewise distinct upstream reasons that share
  # one user-facing meaning, so they collapse to a single atom each.
  # `:session_length_changed` (the host gave a planned date another length than
  # the page showed) stays its own: the date is still there to be chosen.
  # `:group_bookings_paused` (a group type whose host has lost access to group
  # bookings) reads to the booker exactly as an inactive type does: the page
  # no longer offers it, and a refresh shows as much.
  # The series outcomes (`Tymeslot.BookingSeries`) stay their own too: each
  # asks the booker for a different choice, not another time.
  # `:invitation_required` and `:invitation_unavailable` stay their own
  # outcomes, never `:slot_taken`: another time would be refused the same way,
  # so the booker must not be sent back to pick one.
  # `ScheduleCheck`'s own reasons (`:slot_not_offered`,
  # `:slot_availability_unverifiable`) are deliberately absent: they are
  # classified once, by `classify_schedule_check_reason/1` below, which
  # `classify_error/1` falls back to for any other atom.
  @error_classifications %{
    meeting_type_inactive: :meeting_type_inactive,
    group_bookings_paused: :meeting_type_inactive,
    meeting_type_not_found: :meeting_type_not_found,
    meeting_type_missing: :meeting_type_not_found,
    time_conflict: :slot_taken,
    slot_unavailable: :slot_taken,
    session_length_changed: :session_length_changed,
    availability_unverifiable: :availability_unverifiable,
    some_calendars_unavailable: :availability_unverifiable,
    all_calendars_unavailable: :availability_unverifiable,
    fetch_crashed: :availability_unverifiable,
    booking_limit_reached: :booking_limit_reached,
    organizer_required: :organizer_required,
    validation_error: :booking_failed,
    payments_unavailable: :payments_unavailable,
    host_not_found: :host_not_found,
    host_missing: :host_not_found,
    invitation_required: :invitation_required,
    invitation_unavailable: :invitation_unavailable,
    series_not_offered: :series_not_offered,
    series_required: :series_required,
    overlapping_starts: :overlapping_starts,
    invalid_count: :invalid_count,
    package_changed: :package_changed,
    package_only: :package_only,
    guests_not_allowed_on_series: :guests_not_allowed_on_series,
    guests_over_sending_limit: :guests_over_sending_limit
  }

  # `Tymeslot.Bookings.ScheduleCheck` is shared by `Create` and `Reschedule`,
  # so its failure reasons are classified once, here, rather than in a table
  # per caller: a reason ScheduleCheck grows in the future is then picked up
  # by both without either module changing.
  @schedule_check_classifications %{
    slot_not_offered: :slot_taken,
    slot_availability_unverifiable: :slot_taken
  }

  @doc """
  Classifies every failure reason into a semantic atom (see the moduledoc).
  A `refusal/0` passes through unchanged.

  Shared by `Tymeslot.Bookings.Create` and `Tymeslot.Bookings.CreateGroup`.
  """
  @spec classify_error(term()) :: classified_error()
  def classify_error(reason) when is_map_key(@error_classifications, reason),
    do: Map.fetch!(@error_classifications, reason)

  def classify_error(reason) when Refusal.is_refusal(reason), do: reason

  def classify_error({:custom_field_errors, _errors}), do: :custom_field_errors

  # The sessions of a series that cannot be booked, which the booking page
  # shows the booker to choose again.
  def classify_error({:occurrences_unavailable, occurrences} = reason) when is_list(occurrences),
    do: reason

  def classify_error({:checkout_failed, _reason}), do: :checkout_failed

  def classify_error(reason) when is_atom(reason),
    do: classify_schedule_check_reason(reason) || :booking_failed

  def classify_error(_other), do: :booking_failed

  # Once validation has passed, the only failures creating the meeting is
  # expected to meet are the ones the classification names: a lost race, a
  # limit reached, a changeset refusing the booker's input. Anything that
  # classifies as nothing better than `:booking_failed` (a guest row the
  # database refused after sanitising, a calendar job Oban would not insert,
  # a reason nobody wrote a clause for) is a bug or an outage, and is
  # recorded. Two reasons that also classify as `:booking_failed` are not:
  # `:validation_error` is the booker's input refused, and `:database_error`
  # was recorded, with its exception, by `Meetings.Scheduling` where it was
  # raised.
  @not_reported [:validation_error, :database_error]

  @doc """
  Classifies a failed read of the organiser's availability, as
  `classify_error/1` does, but tells a refused calendar apart from a
  transient failure: when the read was unverifiable and one of the
  organiser's calendars is flagged `needs_reauth`, paused by the system and
  read live, or closed to Tymeslot by its server
  (`Tymeslot.Integrations.Calendar.booking_page_health/1`), the
  result is `:host_calendar_disconnected`. That calendar fails every read
  until the organiser acts, so the booker must not be told to try again in a
  few minutes. The health is looked up only on that path, never for a read
  that succeeded or failed for another reason.
  """
  @spec classify_availability_error(term(), pos_integer() | nil) :: classified_error()
  def classify_availability_error(reason, nil), do: classify_error(reason)

  def classify_availability_error(reason, organizer_user_id) when is_integer(organizer_user_id) do
    with :availability_unverifiable <- classify_error(reason),
         {refused, _names} when refused in [:credentials_refused, :calendars_refused] <-
           Calendar.booking_page_health(organizer_user_id) do
      :host_calendar_disconnected
    else
      :taking_bookings -> :availability_unverifiable
      :no_calendar -> :availability_unverifiable
      classified -> classified
    end
  end

  @doc """
  Classifies a failure from creating a booking's meeting, as
  `classify_error/1` does, and records in error tracking any reason that
  classifies as nothing better than `:booking_failed` (see the comment
  above `@not_reported`).
  """
  @spec classify_creation_error(term(), map()) :: classified_error()
  def classify_creation_error(reason, booking_data) do
    case classify_error(reason) do
      :booking_failed when reason not in @not_reported ->
        :ok =
          ErrorTracking.report_error(reason, nil, %{
            organizer_user_id: booking_data.organizer_user_id,
            meeting_type_id: booking_data.meeting_type_id
          })

        :booking_failed

      classified ->
        classified
    end
  end

  @doc """
  Classifies a `Tymeslot.Bookings.ScheduleCheck.validate_slot_on_schedule/6`
  failure reason into the shared vocabulary.

  Returns `nil` for any reason ScheduleCheck does not produce, so a caller can
  fall back to passing the reason through unchanged.
  """
  @spec classify_schedule_check_reason(atom()) :: classified_error() | nil
  def classify_schedule_check_reason(reason)
      when is_map_key(@schedule_check_classifications, reason),
      do: Map.fetch!(@schedule_check_classifications, reason)

  def classify_schedule_check_reason(_reason), do: nil
end
