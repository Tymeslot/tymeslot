defmodule Tymeslot.Integrations.Calendar.Exchange.IntervalItemQueriesTest do
  @moduledoc """
  Which busy interval `Exchange.IntervalItemQueries` takes for an item of the
  main calendar: only one of the login's own mailbox, never one read from
  another person's, however exactly its bounds match.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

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
end
