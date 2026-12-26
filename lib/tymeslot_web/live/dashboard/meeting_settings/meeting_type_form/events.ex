defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.Events do
  @moduledoc """
  The events `MeetingTypeForm` routes to its handler modules, by handler.

  The form reads each list at compile time, for a `handle_event/3` guard. They
  live in a module that depends on nothing, so that read does not tie the form
  to everything the handlers themselves depend on.
  """

  # `commit_custom_reminder` comes from the picker's `ReminderCustomRow` hook
  # when focus leaves the custom row with a value still in it.
  @reminders ~w(update_reminder_input toggle_custom_reminder add_quick_reminder add_reminder
                commit_custom_reminder remove_reminder)

  @groups ~w(toggle_group_bookings change_max_participants toggle_seat_availability
             toggle_last_spots change_last_spots_threshold)

  @lengths ~w(add_length remove_length)

  @offered_times ~w(update_offered_time_input add_offered_time remove_offered_time)

  @sessions ~w(toggle_fixed_dates choose_dates_booked update_session_input add_session
               remove_session cancel_session keep_session edit_session update_session_edit
               save_session_edit discard_session_edit) ++ @offered_times

  @doc "The reminder picker's events, handled by `ReminderHandlers`."
  @spec reminders() :: [String.t()]
  def reminders, do: @reminders

  @doc "The group bookings section's events, handled by `GroupHandlers`."
  @spec groups() :: [String.t()]
  def groups, do: @groups

  @doc "The further lengths' events, handled by `LengthsHandlers`."
  @spec lengths() :: [String.t()]
  def lengths, do: @lengths

  @doc """
  The fixed dates' events, handled by `SessionHandlers`, which hands a
  one-to-one type's offered times on to `OfferedTimeHandlers`.
  """
  @spec sessions() :: [String.t()]
  def sessions, do: @sessions
end
