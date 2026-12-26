defmodule TymeslotWeb.Live.Scheduling.Handlers.BookingErrorMessage do
  @moduledoc """
  Renders `Tymeslot.Bookings.Errors.classified_error/0` reasons, the
  `Tymeslot.Bookings.Policy` and `Tymeslot.Bookings.Validation` refusals
  among them, into user-facing flash copy — display copy is a
  presentation-layer concern, not baked into the domain contract.
  A taken time can be worded by the rendering theme's voice (`voiced/2`).
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Themes.Catalog
  alias TymeslotWeb.Themes.Shared.Voice

  @doc """
  Renders a booking error reason to user-facing flash text.

  Unknown reasons fall back to a generic message rather than leaking
  internals.
  """
  @spec message(term()) :: String.t()
  def message(:slot_taken) do
    dgettext(
      "booking_errors",
      "This time slot is no longer available. Please select a different time."
    )
  end

  def message(:session_length_changed) do
    dgettext(
      "booking_errors",
      "The host has changed how long this meeting lasts. Please check the new times and choose again."
    )
  end

  def message(:availability_unverifiable) do
    dgettext(
      "booking_errors",
      "We couldn't check the host's calendar right now. Please try again in a few minutes."
    )
  end

  # A calendar whose credentials were refused stays unreadable until the
  # organiser reconnects it, so this promises no recovery, and names neither
  # the provider nor the calendar to a public visitor.
  def message(:host_calendar_disconnected) do
    dgettext("booking_errors", "This booking page can't show times right now.")
  end

  def message(:booking_limit_reached) do
    dgettext(
      "booking_errors",
      "The host is no longer accepting bookings for this period. Please pick a different day."
    )
  end

  def message(:meeting_type_inactive) do
    dgettext(
      "booking_errors",
      "This meeting type is no longer available. Please refresh the page."
    )
  end

  def message(:meeting_type_not_found) do
    dgettext(
      "booking_errors",
      "This meeting type is no longer available. Please go back and select another."
    )
  end

  def message(:organizer_required) do
    dgettext("booking_errors", "Organiser is required for booking")
  end

  def message(:booking_failed) do
    dgettext("booking_errors", "Failed to save meeting to database")
  end

  def message(:payments_unavailable) do
    dgettext(
      "booking_errors",
      "Payments are not available for this booking. Please contact the host."
    )
  end

  def message(:host_not_found) do
    dgettext("booking_errors", "Host could not be found. Please refresh and try again.")
  end

  def message(:custom_field_errors) do
    dgettext("booking_errors", "Please fill in all required fields before submitting.")
  end

  def message(:checkout_failed) do
    dgettext("booking_errors", "We couldn't start the payment process. Please try again.")
  end

  def message(:invitation_required) do
    dgettext(
      "booking_errors",
      "This meeting type can be booked only with a personal invitation link."
    )
  end

  def message(:invitation_unavailable) do
    dgettext(
      "booking_errors",
      "This invitation link has already been used or is no longer valid. Please contact the host for a new one."
    )
  end

  def message(:series_not_offered) do
    dgettext("booking_errors", "This meeting type can't be booked as a series at the moment.")
  end

  def message(:package_changed) do
    dgettext(
      "booking_errors",
      "The dates of this package have changed. Please check them before you book."
    )
  end

  def message(:package_only) do
    dgettext(
      "booking_errors",
      "The dates of this meeting type are now booked together, as one package."
    )
  end

  def message(:package_ended) do
    dgettext(
      "booking_errors",
      "This meeting type is no longer booked as a package. Please choose a date and time."
    )
  end

  def message(:package_unavailable) do
    dgettext(
      "booking_errors",
      "This package can no longer be booked: at least one of its dates is full or closed."
    )
  end

  def message(:package_already_booked) do
    dgettext(
      "booking_errors",
      "You have already booked this package. Check your email for your booking confirmation."
    )
  end

  def message(:package_payment_open) do
    dgettext(
      "booking_errors",
      "A payment for this email is still open for this package. Finish that payment, or try again in about half an hour."
    )
  end

  def message(:series_required) do
    dgettext(
      "booking_errors",
      "This meeting type is booked as a series. Please choose your sessions."
    )
  end

  def message(:overlapping_starts) do
    dgettext("booking_errors", "Two of your sessions overlap. Please choose different times.")
  end

  def message(:invalid_count) do
    dgettext("booking_errors", "Please choose a number of sessions this meeting type offers.")
  end

  def message(:guests_not_allowed_on_series) do
    dgettext(
      "booking_errors",
      "Guests can only be added to a single booking. Please remove your guests to book a series."
    )
  end

  # The host's sending budget or a guest's own limit refused the guests'
  # invitations (`Tymeslot.AccountLimits.SendingBudget`). Which one is not said:
  # the visitor can do the same about either.
  def message(:guests_over_sending_limit) do
    dgettext(
      "booking_errors",
      "Your guests can't be invited right now. Please remove them to book, or try again later."
    )
  end

  # The booking page shows which sessions are taken; this is the fallback for
  # a surface that can only flash a message.
  def message({:occurrences_unavailable, _occurrences}) do
    dgettext(
      "booking_errors",
      "Some of your sessions are no longer available. Please review them."
    )
  end

  def message(:failed_to_update_meeting) do
    dgettext("booking_errors", "Failed to process booking. Please try again.")
  end

  def message(:meeting_not_found) do
    dgettext("booking_errors", "This meeting could not be found. Please refresh and try again.")
  end

  def message(:already_booked) do
    dgettext(
      "booking_errors",
      "You already have a spot at this time. Check your email for your booking confirmation."
    )
  end

  # The booker left a checkout for this slot unfinished (the browser's back
  # button out of Stripe, say); its hold keeps their seat until the checkout
  # expires.
  def message(:seat_held) do
    dgettext(
      "booking_errors",
      "A payment for this email is still open for this time. Finish that payment, or try again in about half an hour."
    )
  end

  def message(:already_cancelled) do
    dgettext("booking_errors", "This booking has already been cancelled or moved.")
  end

  def message(:group_meeting_not_reschedulable) do
    dgettext(
      "booking_errors",
      "This is a group booking, so each participant moves their own spot from their confirmation email."
    )
  end

  def message(:managed_by_host) do
    dgettext(
      "booking_errors",
      "This meeting was arranged by a poll, so only its host can move it. If the new time doesn't suit you, reply to your invitation."
    )
  end

  def message(:changes_by_host) do
    dgettext(
      "booking_errors",
      "To change this booking, please contact the host. You can reply to your confirmation email."
    )
  end

  def message(:seat_not_movable) do
    dgettext(
      "booking_errors",
      "This spot can no longer be moved. Cancel it and book a new time instead, or contact the host."
    )
  end

  def message(:part_of_package) do
    dgettext(
      "booking_errors",
      "The dates of a package belong together, so you can't move or cancel just one. You can cancel the whole package."
    )
  end

  def message(:seat_time_unchanged) do
    dgettext(
      "booking_errors",
      "This is your current time. Pick a different time to move your spot."
    )
  end

  # Step-requirement refusals: the booker has not chosen enough yet to move on.
  # The copy lives here so the public multi-locale page never flashes an
  # English string from `Availability.Calculate` or `MeetingTypes.Duration`.
  def message(:duration_required) do
    dgettext("booking_errors", "Please select a meeting duration")
  end

  def message(:duration_invalid) do
    dgettext("booking_errors", "Invalid meeting duration selected")
  end

  def message(:date_required) do
    dgettext("booking_errors", "Please select a date")
  end

  def message(:time_required) do
    dgettext("booking_errors", "Please select a time")
  end

  def message(:selection_required) do
    dgettext("booking_errors", "Please select a date and time")
  end

  # Refusals from the booking rules (`Policy`, `Validation`, `CreateAdHoc`).
  def message({:not_cancellable, :completed}),
    do: dgettext("booking_errors", "Cannot cancel a completed meeting")

  def message({:not_cancellable, :expired}),
    do: dgettext("booking_errors", "Cannot cancel an expired meeting")

  def message({:not_cancellable, :request_lapsed}),
    do: request_lapsed_message()

  def message({:not_cancellable, :awaiting_verification}),
    do:
      dgettext(
        "booking_errors",
        "This booking is not confirmed yet. If you do not confirm it, it will be released on its own."
      )

  def message({:not_cancellable, :started}),
    do: dgettext("booking_errors", "Cannot cancel a meeting that has already started")

  def message({:not_cancellable, :past}),
    do: dgettext("booking_errors", "Cannot cancel a meeting that has already occurred")

  def message({:not_cancellable, :held_for_series_payment}),
    do:
      dgettext(
        "booking_errors",
        "This session is waiting for its series to be paid for. Until then the series can only be released as a whole."
      )

  def message({:not_reschedulable, :cancelled}),
    do: dgettext("booking_errors", "Cannot reschedule a cancelled meeting")

  def message({:not_reschedulable, :completed}),
    do: dgettext("booking_errors", "Cannot reschedule a completed meeting")

  def message({:not_reschedulable, :expired}),
    do: dgettext("booking_errors", "Cannot reschedule an expired meeting")

  def message({:not_reschedulable, :request_lapsed}),
    do: request_lapsed_message()

  def message({:not_reschedulable, :awaiting_verification}),
    do:
      dgettext(
        "booking_errors",
        "This booking is not confirmed yet. Confirm it from the link in your email first."
      )

  def message({:not_reschedulable, :started}),
    do: dgettext("booking_errors", "Cannot reschedule a meeting that has already started")

  def message({:not_reschedulable, :past}),
    do: dgettext("booking_errors", "Cannot reschedule a meeting that has already occurred")

  def message({:not_reschedulable, :awaiting_approval}),
    do:
      dgettext("booking_errors", "Cannot request a reschedule while the booking awaits approval")

  def message({:not_reschedulable, :held_for_series_approval}),
    do:
      dgettext(
        "booking_errors",
        "This session is part of a request that is waiting for the host's answer, so it can't be moved yet."
      )

  def message({:not_reschedulable, :planned}),
    do:
      dgettext(
        "booking_errors",
        "A fixed date is moved from its meeting type, together with everyone booked on it"
      )

  def message({:not_reschedulable, :already_requested}),
    do: dgettext("booking_errors", "A reschedule request is already waiting for an answer")

  # Reuses the msgid `localization_helpers.ex` already defines (and every
  # locale already translates) for the same problem.
  def message(:invalid_datetime), do: dgettext("booking_errors", "Invalid date/time")

  def message(:in_past), do: dgettext("booking_errors", "Booking time must be in the future")

  def message({:too_soon, hours}),
    do:
      dgettext("booking_errors", "Booking requires at least %{hours} hours in advance",
        hours: hours
      )

  def message({:too_far_ahead, days}),
    do:
      dgettext("booking_errors", "You cannot book more than %{days} days in advance", days: days)

  def message(:title_required), do: dgettext("booking_errors", "Title is required")

  def message(:attendee_name_required),
    do: dgettext("booking_errors", "Attendee name is required")

  def message(:attendee_email_required),
    do: dgettext("booking_errors", "Attendee email is required")

  def message(:attendee_is_organizer),
    do: dgettext("booking_errors", "The guest email must differ from your own address")

  def message(:end_before_start),
    do: dgettext("booking_errors", "End time must be after start time")

  def message(:invalid_reminders),
    do: dgettext("booking_errors", "The reminders for this meeting are not valid")

  def message(:meeting_creation_failed),
    do: dgettext("booking_errors", "Failed to create meeting")

  def message(_other), do: unrecognised_message()

  @doc """
  Whether a visitor shown `message`, a rendered failure to load free times,
  gains anything by trying again. Only a calendar its host has to reconnect
  rules that out.
  """
  @spec retry_helps?(String.t() | nil) :: boolean()
  def retry_helps?(message), do: message != message(:host_calendar_disconnected)

  @doc """
  Like `message/1`, but a reason it does not recognise renders `fallback`
  instead of the booking-specific generic message, for callers outside the
  booking submission (cancelling, rescheduling) whose generic failure reads
  differently.
  """
  @spec message(term(), String.t()) :: String.t()
  def message(reason, fallback) do
    unrecognised = unrecognised_message()

    case message(reason) do
      ^unrecognised -> fallback
      rendered -> rendered
    end
  end

  @doc """
  `message/1`, in the voice of the theme with id `theme_id` where that voice
  words the line. Only a taken time (`:slot_taken`) is a voice line; every
  other reason, a theme without a voice and an unknown or missing id keep
  `message/1`'s wording.
  """
  @spec voiced(atom() | String.t(), String.t() | nil) :: String.t()
  def voiced(:slot_taken, theme_id),
    do: Voice.line(voice(theme_id), :slot_taken, %{}, fn -> message(:slot_taken) end)

  def voiced(reason, _theme_id), do: message(reason)

  defp voice(theme_id) when is_binary(theme_id) do
    case Catalog.id_to_key(theme_id) do
      {:ok, key} -> Voice.of(key)
      {:error, _unknown} -> nil
    end
  end

  defp voice(_no_theme), do: nil

  # The host asked for a new time and none was picked before the request's
  # deadline, so the meeting is over; whoever opens its links can only book
  # afresh.
  defp request_lapsed_message do
    dgettext(
      "booking_errors",
      "The request to pick a new time for this meeting has lapsed, so it is no longer booked. You're welcome to book a new time."
    )
  end

  defp unrecognised_message do
    dgettext("booking_errors", "Failed to create meeting. Please try again.")
  end
end
