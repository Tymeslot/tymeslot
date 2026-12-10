defmodule Tymeslot.Integrations.Calendar.Exchange.BookingFolder do
  @moduledoc """
  Which folder of an Exchange login a booking is written to: the calendar
  nominated for it (`default_booking_calendar_id`, which carries a meeting
  type's own calendar where it names one), else the login's main calendar
  (the one `Calendar.Blocking` keeps blocking for bookings), else the
  mailbox's default, so there is always one.

  Another person's calendar is used only when a booking was sent to it, and
  a nominated calendar the calendar list no longer holds is not used at all:
  the login usually keeps its rights to a mailbox taken off the list, which
  an archived or copied meeting type may still name, so the booking would
  land in that person's diary. A list never discovered (empty) cannot say,
  and the nomination stands.
  """

  require Logger

  alias Tymeslot.Integrations.Calendar.CalendarEntry

  @doc "The folder id to book into, or `:calendar` for the mailbox's default."
  @spec resolve(map()) :: String.t() | :calendar
  def resolve(integration) do
    calendars = Map.get(integration, :calendar_list) || []

    case Map.get(integration, :default_booking_calendar_id) do
      nominated when nominated in [nil, ""] -> main(calendars)
      nominated when calendars == [] -> nominated
      nominated -> listed_or_main(integration, calendars, nominated)
    end
  end

  defp listed_or_main(integration, calendars, nominated) do
    if Enum.any?(calendars, &(CalendarEntry.normalize(&1).id == nominated)) do
      nominated
    else
      Logger.warning("Exchange booking calendar is no longer listed; booking into the main one",
        calendar_integration_id:
          Map.get(integration, :calendar_integration_id) || Map.get(integration, :id)
      )

      main(calendars)
    end
  end

  defp main(calendars) do
    calendars
    |> Enum.map(&CalendarEntry.normalize/1)
    |> Enum.find_value(:calendar, &if(&1.primary and CalendarEntry.own?(&1), do: &1.id))
  end
end
