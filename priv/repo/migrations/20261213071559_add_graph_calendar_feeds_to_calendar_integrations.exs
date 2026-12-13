defmodule Tymeslot.Repo.Migrations.AddGraphCalendarFeedsToCalendarIntegrations do
  @moduledoc """
  Stores a Microsoft Graph delta feed per Outlook calendar other than the
  account's default: its delta link and when the bootstrap that issued it
  ran, keyed by the calendar's id.

  A map beside `graph_delta_link` rather than in place of it, because the
  default calendar's feed (`/me/calendarView/delta`) and its link stay as
  they are, while each other calendar is read through its own
  (`/me/calendars/{id}/calendarView/delta`).

  Nullable with no database default, like `exchange_sync_states`: a null
  says what an empty map would, that no calendar has a feed of its own yet,
  so no row needs rewriting. Each calendar's first sync then caches its
  events without reconciling the bookings linked to them.
  """

  use Ecto.Migration

  def change do
    alter table(:calendar_integrations) do
      add(:graph_calendar_feeds, :map)
    end
  end
end
