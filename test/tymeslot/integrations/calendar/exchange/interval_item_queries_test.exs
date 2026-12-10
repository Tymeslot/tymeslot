defmodule Tymeslot.Integrations.Calendar.Exchange.IntervalItemQueriesTest do
  @moduledoc """
  Which busy interval `Exchange.IntervalItemQueries` takes for an item: one of
  the mailbox whose main calendar holds the item (the login's own, or another
  person's the login lists), never one read from any other mailbox, however
  exactly its bounds match.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Exchange.IntervalItemQueries

  @start_at ~U[2026-09-01 09:00:00.000000Z]
  @end_at ~U[2026-09-01 10:00:00.000000Z]

  setup do
    integration = insert(:calendar_integration, provider: "exchange", calendar_list: [])

    # The booking, as the item read caches it in the main calendar.
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "exchange",
      provider_calendar_id: "calendar",
      provider_event_id: "item-1",
      role: EventRole.display_only(),
      uid: "booking-uid",
      all_day: false,
      start_at: @start_at,
      end_at: @end_at
    )

    %{integration: integration}
  end

  test "takes the login's own interval with the item's bounds for that item", %{
    integration: integration
  } do
    busy =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "exchange",
        provider_calendar_id: "mailbox",
        provider_event_id: nil,
        role: EventRole.busy_only(),
        uid: "busy-mailbox",
        all_day: false,
        start_at: @start_at,
        end_at: @end_at,
        provider_metadata: %{"busy_type" => "busy", "count" => 1}
      )

    assert [%{provider_event_id: "item-1"}] =
             IntervalItemQueries.put_item_ids([busy], integration.id)
  end

  test "never takes another person's interval for an item of the main calendar", %{
    integration: integration
  } do
    # Alex being busy at exactly the time of the host's booking says nothing
    # about the booking; taken for it, Alex's busy time would stop blocking it.
    busy =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "exchange",
        provider_calendar_id: "alex-cal",
        provider_event_id: nil,
        role: EventRole.busy_only(),
        uid: "busy-alex-cal",
        all_day: false,
        start_at: @start_at,
        end_at: @end_at,
        provider_metadata: %{"busy_type" => "busy", "count" => 1}
      )

    assert [%{provider_event_id: nil}] = IntervalItemQueries.put_item_ids([busy], integration.id)
  end

  describe "an item in another person's calendar" do
    setup %{integration: integration} do
      integration =
        integration
        |> Changeset.change(calendar_list: [delegated("alex-cal"), delegated("bob-cal")])
        |> Repo.update!()

      # A booking in Alex's calendar, as the item read caches it.
      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "exchange",
        provider_calendar_id: "alex-cal",
        provider_event_id: "alex-item",
        role: EventRole.display_only(),
        uid: "alex-booking-uid",
        all_day: false,
        start_at: ~U[2026-09-02 09:00:00.000000Z],
        end_at: ~U[2026-09-02 10:00:00.000000Z]
      )

      %{integration: integration}
    end

    test "is taken for Alex's interval with its bounds", %{integration: integration} do
      busy = interval(integration, "alex-cal")

      assert [%{provider_event_id: "alex-item"}] =
               IntervalItemQueries.put_item_ids([busy], integration.id)
    end

    test "is never taken for Bob's interval with the same bounds", %{integration: integration} do
      busy = interval(integration, "bob-cal")

      assert [%{provider_event_id: nil}] =
               IntervalItemQueries.put_item_ids([busy], integration.id)
    end

    test "is never taken for the login's own interval with the same bounds", %{
      integration: integration
    } do
      busy = interval(integration, "mailbox")

      assert [%{provider_event_id: nil}] =
               IntervalItemQueries.put_item_ids([busy], integration.id)
    end

    test "is taken for Alex's interval beside Bob's with the same bounds", %{
      integration: integration
    } do
      # Each mailbox counts its own intervals: Bob being busy at the same
      # time says nothing about which of Alex's items Alex's interval is.
      rows = [interval(integration, "alex-cal"), interval(integration, "bob-cal")]

      assert [
               {"alex-cal", "alex-item"},
               {"bob-cal", nil}
             ] =
               rows
               |> IntervalItemQueries.put_item_ids(integration.id)
               |> Enum.map(&{&1.provider_calendar_id, &1.provider_event_id})
               |> Enum.sort()
    end
  end

  defp delegated(id),
    do: %CalendarEntry{
      id: id,
      name: "Calendar",
      selected: true,
      owner_address: "#{String.trim_trailing(id, "-cal")}@example.com"
    }

  defp interval(integration, calendar_id) do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "exchange",
      provider_calendar_id: calendar_id,
      provider_event_id: nil,
      role: EventRole.busy_only(),
      uid: "busy-#{calendar_id}",
      all_day: false,
      start_at: ~U[2026-09-02 09:00:00.000000Z],
      end_at: ~U[2026-09-02 10:00:00.000000Z],
      provider_metadata: %{"busy_type" => "busy", "count" => 1}
    )
  end
end
