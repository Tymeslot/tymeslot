defmodule Tymeslot.Repo.Migrations.ClearPasswordCalendarsFlaggedForARefusedWriteTest do
  @moduledoc """
  A calendar marked for reconnection is not synced, so one that signs in with
  a password and was marked for a single refused booking would stay out of use
  although its login works.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :migrations
  @moduletag sync: :migrations

  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_226_050_610

  @write_refused "Your calendar connection does not allow Tymeslot to add bookings to it. Please reconnect the integration and allow Tymeslot to create and edit events."
  @login_refused "The calendar server rejected the stored credentials. Please reconnect the calendar."

  defp marked(provider, cause, text) do
    insert(:calendar_integration,
      provider: provider,
      needs_reauth: true,
      reauth_cause: cause,
      reauth_flagged_at: ~U[2026-12-01 09:00:00Z],
      sync_error: text
    )
  end

  defp reload(integration), do: Repo.get!(CalendarIntegrationSchema, integration.id)

  defp synced_ids, do: Enum.map(CalendarIntegrationQueries.list_active_page(0, 100), & &1.id)

  test "a password calendar marked for a refused booking is synced again" do
    recorded = marked("caldav", :write_unauthorized, @write_refused)
    exchange = marked("exchange", :write_unauthorized, @write_refused)
    before_causes = marked("nextcloud", nil, @write_refused)
    ids = Enum.map([recorded, exchange, before_causes], & &1.id)

    assert synced_ids() -- ids == synced_ids()

    MigrationRunner.replay!(@version)

    assert ids -- synced_ids() == []

    assert %{
             needs_reauth: false,
             reauth_cause: nil,
             sync_error: nil,
             reauth_flagged_at: ~U[2026-12-01 09:00:00Z]
           } = reload(recorded)

    assert %{needs_reauth: false, sync_error: nil} = reload(before_causes)
  end

  test "a calendar marked for anything else stays marked" do
    kept = [
      marked("caldav", :other, @login_refused),
      marked("caldav", nil, @login_refused),
      marked("exchange", nil, nil),
      marked("google", :write_unauthorized, @write_refused),
      marked("outlook", nil, @write_refused)
    ]

    MigrationRunner.replay!(@version)

    assert Enum.map(kept, &{reload(&1).needs_reauth, reload(&1).sync_error}) ==
             Enum.map(kept, &{true, &1.sync_error})
  end
end
