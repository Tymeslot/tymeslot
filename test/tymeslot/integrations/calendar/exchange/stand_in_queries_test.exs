defmodule Tymeslot.Integrations.Calendar.Exchange.StandInQueriesTest do
  @moduledoc """
  Which rows the dashboard writes ahead of a sync block by themselves
  (`Exchange.StandInQueries.role/1`), and which of them a sync settles: an
  event in a mailbox's main calendar, the login's own or another person's,
  blocks until a read of that mailbox has covered it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Exchange.StandInQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema

  setup do
    integration =
      insert(:calendar_integration,
        provider: "exchange",
        calendar_list: [
          %CalendarEntry{id: "own-cal", name: "Calendar", primary: true, selected: true},
          %CalendarEntry{id: "second-folder", name: "Second", selected: true},
          %CalendarEntry{
            id: "alex-cal",
            name: "Calendar",
            selected: true,
            owner_address: "alex@example.com"
          }
        ]
      )

    %{integration: integration}
  end

  describe "role/1" do
    test "blocks in the login's main calendar", %{integration: integration} do
      assert StandInQueries.role(row(integration, "own-cal")) == EventRole.both()
    end

    test "blocks in another person's calendar", %{integration: integration} do
      assert StandInQueries.role(row(integration, "alex-cal")) == EventRole.both()
    end

    test "blocks nothing in another folder of the login's", %{integration: integration} do
      assert StandInQueries.role(row(integration, "second-folder")) == EventRole.display_only()
    end
  end

  describe "settle/3" do
    test "settles the stand-ins of every mailbox read", %{integration: integration} do
      own = stand_in(integration, "own-cal")
      alex = stand_in(integration, "alex-cal")

      assert :ok = StandInQueries.settle(integration.id, DateTime.utc_now(), [])

      assert role_of(own) == EventRole.display_only()
      assert role_of(alex) == EventRole.display_only()
    end

    test "keeps blocking a stand-in of a mailbox whose read failed", %{integration: integration} do
      own = stand_in(integration, "own-cal")
      alex = stand_in(integration, "alex-cal")

      assert :ok = StandInQueries.settle(integration.id, DateTime.utc_now(), ["alex-cal"])

      assert role_of(own) == EventRole.display_only()
      assert role_of(alex) == EventRole.both()
    end
  end

  defp row(integration, calendar_id),
    do: %{calendar_integration_id: integration.id, provider_calendar_id: calendar_id}

  defp stand_in(integration, calendar_id) do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "exchange",
      provider_calendar_id: calendar_id,
      role: EventRole.both(),
      updated_at: DateTime.add(DateTime.utc_now(), -1, :minute)
    )
  end

  defp role_of(row), do: Repo.get!(ProviderCalendarEventSchema, row.id).role
end
