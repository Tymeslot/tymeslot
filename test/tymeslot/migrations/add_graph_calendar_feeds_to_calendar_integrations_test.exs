defmodule Tymeslot.Migrations.AddGraphCalendarFeedsToCalendarIntegrationsTest do
  @moduledoc """
  Rolls the migration back and forward over an existing Outlook
  integration: it reads back with no calendar feeds, so its first sync
  bootstraps every calendar besides the default without reconciling
  bookings, and `down` restores the old shape.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_213_071_559

  test "an existing integration reads back with no calendar feeds" do
    integration =
      insert(:calendar_integration,
        provider: "outlook",
        graph_delta_link: "https://graph.microsoft.com/v1.0/me/calendarView/delta?$deltatoken=a",
        calendar_list: [
          %{"id" => "own-default", "primary" => true, "selected" => true},
          %{"id" => "own-projects", "selected" => true}
        ]
      )

    MigrationRunner.rerun!(@version)

    assert [[nil]] =
             Repo.query!(
               "SELECT graph_calendar_feeds FROM calendar_integrations WHERE id = $1",
               [integration.id]
             ).rows

    {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
    assert CalendarFeed.calendar_feeds(loaded) == [{:calendar, "own-projects"}]
    assert CalendarFeed.link(loaded, {:calendar, "own-projects"}) == nil
    assert CalendarFeed.first_read?(loaded, {:calendar, "own-projects"})
    assert loaded.graph_delta_link =~ "$deltatoken=a"
  end

  test "down drops the column" do
    MigrationRunner.down!(@version)

    assert [] =
             Repo.query!(
               "SELECT 1 FROM information_schema.columns WHERE table_name = 'calendar_integrations' AND column_name = 'graph_calendar_feeds'"
             ).rows
  end
end
