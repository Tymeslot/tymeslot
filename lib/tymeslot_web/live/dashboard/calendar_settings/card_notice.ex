defmodule TymeslotWeb.Dashboard.CalendarSettings.CardNotice do
  @moduledoc """
  The notices a calendar integration's card shows: whatever needs the
  owner's action first (the connection, then changes its server refused),
  and, under it, the calendars that cannot be read, which nothing else about
  a connection that otherwise works would show, and those its server stopped
  listing, which the owner dismisses from the same card and so must always be
  able to see.
  """
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.DisplayHelpers
  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.Calendar.SyncNotice
  alias Tymeslot.Integrations.Calendar.SystemPause
  alias TymeslotWeb.Components.Dashboard.Integrations.Shared.ConnectionLabels

  @doc """
  The card's notices for `integration`, given its health state, its stuck
  changes (`nil` for none) and the ids of the calendars bookings go into, in
  the order shown; `[]` when there is nothing to say.
  """
  @spec notice(CalendarIntegrationSchema.t() | map(), map() | nil, map() | nil, [String.t()]) ::
          [String.t()]
  def notice(integration, health_state, stuck, booking_ids) do
    refused = refused_notice(integration)
    left_out = left_out_notice(integration)
    move_bookings = move_bookings_text(integration, booking_ids)

    Enum.reject(
      [
        paused_notice(integration) ||
          ConnectionLabels.calendar_notice(integration, health_state) || stuck_notice(stuck),
        followed_by(refused, move_bookings),
        if(refused, do: left_out, else: followed_by(left_out, move_bookings)),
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

  defp refused_notice(integration) do
    notice = if reading?(integration), do: SyncNotice.refused_calendar(integration)
    if notice, do: ConnectionLabels.translate_reason(notice)
  end

  defp left_out_notice(integration) do
    if reading?(integration),
      do: integration |> SyncNotice.left_out_calendars() |> left_out_text()
  end

  # What either notice advises is refused for a calendar bookings go into, so
  # it follows the one that names the calendar.
  defp move_bookings_text(integration, booking_ids) do
    if Enum.any?(booking_ids, &ReadRefusal.recorded?(integration, &1)) do
      dgettext(
        "dashboard_calendar_settings",
        "Bookings go into “%{calendar}”. Before you can set it to “Show only” or “Off”, choose another calendar for them.",
        calendar: ReadRefusal.calendar_name(integration, integration.reads_refused_calendar_id)
      )
    end
  end

  defp followed_by(nil, _more), do: nil
  defp followed_by(notice, nil), do: notice
  defp followed_by(notice, more), do: notice <> " " <> more

  # A connection that is off, paused or awaiting reconnection reads none of
  # its calendars, and says so itself.
  defp reading?(%{is_active: true, needs_reauth: false} = integration),
    do: not SystemPause.paused?(integration)

  defp reading?(_integration), do: false

  defp left_out_text([]), do: nil

  defp left_out_text(calendars) do
    dngettext(
      "dashboard_calendar_settings",
      "Tymeslot cannot read the calendar %{calendars}. Until it can, your booking page offers no times, and your free/busy feed leaves this calendar's times out or shows old ones. If someone shares it with you, ask them to share it again. To offer times without it, set it to “Show only” or “Off”.",
      "Tymeslot cannot read the calendars %{calendars}. Until it can, your booking page offers no times, and your free/busy feed leaves their times out or shows old ones. If someone shares them with you, ask them to share them again. To offer times without them, set them to “Show only” or “Off”.",
      length(calendars),
      calendars:
        Enum.map_join(calendars, ", ", &"“#{DisplayHelpers.extract_calendar_display_name(&1)}”")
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
