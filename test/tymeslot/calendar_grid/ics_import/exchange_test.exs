defmodule Tymeslot.CalendarGrid.IcsImport.ExchangeTest do
  @moduledoc """
  Covers importing an `.ics` file into an Exchange calendar, which takes
  single events but no series.
  """

  use Tymeslot.DataCase, async: true

  import Mox
  import Tymeslot.Factory

  @moduletag :calendar
  @moduletag :integration

  alias Tymeslot.CalendarGrid.IcsImport
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias TymeslotWeb.Dashboard.IcsImportFlow

  setup :verify_on_exit!

  test "writes no series, rather than its first date, and says so" do
    user = insert(:user)

    integration =
      insert(:calendar_integration, user: user, provider: "exchange", calendar_list: [])

    {:ok, target} = IcsImport.target(user.id, integration.id, nil)

    events = [
      %{
        summary: "Weekly",
        start_time: ~U[2026-11-05 09:00:00Z],
        end_time: ~U[2026-11-05 10:00:00Z],
        all_day: false,
        recurrence_rule: "FREQ=WEEKLY"
      },
      %{
        summary: "Once",
        start_time: ~U[2026-11-06 09:00:00Z],
        end_time: ~U[2026-11-06 10:00:00Z],
        all_day: false
      }
    ]

    expect(Tymeslot.CalendarMock, :create_event, fn %{summary: "Once"} = data, _context ->
      {:ok, CreatedEvent.new(data.uid)}
    end)

    assert %{created: 1, failed: 0, rules_refused: 1, series_refused: 1} =
             summary = IcsImport.run(target, %{events: events})

    assert {:warning, message} = IcsImportFlow.result_flash({:ok, summary})
    assert message =~ "can't add repeating events to an Exchange calendar"
  end
end
