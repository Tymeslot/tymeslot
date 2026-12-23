defmodule TymeslotWeb.Dashboard.CalendarSettings.CardNotice do
  @moduledoc """
  The notices a calendar integration's card shows: whatever needs the
  owner's action first (the connection, then changes its server refused),
  and, under it, the calendars its server stopped listing, which the owner
  dismisses from the same card and so must always be able to see.
  """
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.SystemPause
  alias TymeslotWeb.Components.Dashboard.Integrations.Shared.ConnectionLabels

  @doc """
  The card's notices for `integration`, given its health state and its
  stuck changes (`nil` for none), in the order shown; `[]` when there is
  nothing to say.
  """
  @spec notice(CalendarIntegrationSchema.t() | map(), map() | nil, map() | nil) ::
          [String.t()]
  def notice(integration, health_state, stuck) do
    Enum.reject(
      [
        paused_notice(integration) ||
          ConnectionLabels.calendar_notice(integration, health_state) || stuck_notice(stuck),
        removed_notice(Map.get(integration, :removed_calendars, []))
      ],
      &is_nil/1
    )
  end

  # The card's switch stays on while the system has a calendar paused, so the
  # notice is what tells the owner what that does to their booking page and
  # how to end it. A subscription has no Reconnect button, so only a calendar
  # that closes the page, which a subscription never does, is told to use it.
  # Switching off the only calendar a booking can be written to takes the page
  # down altogether, so that is offered only beside another one.
  defp paused_notice(integration) do
    if SystemPause.paused?(integration), do: paused_text(SystemPause.effect(integration))
  end

  defp paused_text(:closes_booking_page),
    do:
      dgettext(
        "dashboard_calendar_settings",
        "Paused after repeated failures, so your booking page offers no times. Reconnect it to resume. If you have another calendar connected, you can switch this one off instead, to offer times without it."
      )

  defp paused_text(:keeps_known_events),
    do:
      dgettext(
        "dashboard_calendar_settings",
        "Paused after repeated failures. Only the events already known from it block times. Once it works again, switch it off and on to resume."
      )

  defp paused_text(:none),
    do:
      dgettext(
        "dashboard_calendar_settings",
        "Paused after repeated failures. Once it works again, switch it off and on to resume."
      )

  # A change the server kept refusing is no longer sent, so until the owner
  # retries it the calendar differs from what the grid shows. The error is
  # stored as an English msgid (a CalDAV error, or Tymeslot's own reason for
  # skipping the change) and translated as it is shown.
  defp stuck_notice(nil), do: nil

  defp stuck_notice(%{count: count, last_error: nil}) do
    dngettext(
      "dashboard_calendar_settings",
      "1 change made here was not saved to this calendar.",
      "%{count} changes made here were not saved to this calendar.",
      count
    )
  end

  defp stuck_notice(%{count: count, last_error: error}) do
    dngettext(
      "dashboard_calendar_settings",
      "1 change made here was not saved to this calendar. Last error: %{error}",
      "%{count} changes made here were not saved to this calendar. Last error: %{error}",
      count,
      error: ConnectionLabels.translate_reason(error)
    )
  end

  # A calendar the server stopped listing is no longer used, which the owner
  # sees until they dismiss it.
  defp removed_notice([]), do: nil

  defp removed_notice([%{name: calendar}]) do
    dgettext(
      "dashboard_calendar_settings",
      "“%{calendar}” is no longer on your calendar server, so Tymeslot has stopped using it.",
      calendar: calendar
    )
  end

  defp removed_notice(removed) do
    dngettext(
      "dashboard_calendar_settings",
      "%{count} calendar is no longer on your calendar server, so Tymeslot has stopped using it: %{calendars}",
      "%{count} calendars are no longer on your calendar server, so Tymeslot has stopped using them: %{calendars}",
      length(removed),
      calendars: Enum.map_join(removed, ", ", &"“#{&1.name}”")
    )
  end
end
