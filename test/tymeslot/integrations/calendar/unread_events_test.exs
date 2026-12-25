defmodule Tymeslot.Integrations.Calendar.UnreadEventsTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AdminAlertDelivery.DigestEntrySchema
  alias Tymeslot.Integrations.Calendar.InvalidEventReport
  alias Tymeslot.Integrations.Calendar.UnreadEvents
  alias Tymeslot.Integrations.Shared.StoredReason
  alias Tymeslot.Workers.EmailWorker

  @work "/calendars/host/work/"
  @team "/calendars/host/team/"

  setup :capture_scoped_admin_alerts

  setup do
    %{integration: insert_integration()}
  end

  defp insert_integration(attrs \\ []) do
    calendars = for id <- [@work, @team], do: %{id: id, path: id, name: id, selected: true}
    defaults = [provider: "caldav", calendar_paths: [@work, @team], calendar_list: calendars]
    insert(:calendar_integration, Keyword.merge(defaults, attrs))
  end

  defp sync(integration, calendar_id \\ @work, read \\ :full, events, result \\ :ok) do
    UnreadEvents.tracking(integration, calendar_id, read, fn ->
      UnreadEvents.unparsed(:caldav, Enum.map(events, &skipped/1))
      result
    end)
  end

  # An event as the parser gives one it skipped; an empty map stands for a
  # resource it could not read.
  defp skipped(event) when event == %{}, do: event
  defp skipped(event), do: Map.merge(%{uid: nil, start_time: nil}, event)

  defp notice(integration) do
    case UnreadEvents.verdict(integration) do
      {:completed, notice} -> StoredReason.translate(notice)
      :ok -> nil
    end
  end

  test "names an event that could not be read", %{integration: integration} do
    assert :ok = sync(integration, [%{uid: "a", summary: "Night shift"}])

    assert notice(integration) ==
             "Tymeslot could not read some events or dates in this calendar, such as “Night shift”, so visitors may be able to book those times. Check the events in your calendar app."
  end

  test "names the first event with a title, and does without one", %{integration: integration} do
    sync(integration, [%{}, %{uid: "a", summary: " "}])

    assert notice(integration) =~ "some events or dates in this calendar, so visitors"

    sync(integration, [%{}, %{uid: "a", summary: "First"}, %{uid: "b", summary: "Second"}])
    assert notice(integration) =~ "“First”"
  end

  test "stores a title the database would refuse", %{integration: integration} do
    sync(integration, [%{uid: "a", summary: "Night\x00 shift" <> String.duplicate("!", 200)}])

    assert notice(integration) =~ "“Night shift!!"
    refute notice(integration) =~ String.duplicate("!", 80)
  end

  test "leaves out events that would not have blocked a time to come", %{
    integration: integration
  } do
    sync(integration, [
      %{uid: "a", summary: "Free", transparency: "transparent"},
      %{uid: "b", summary: "Cancelled", status: "CANCELLED"},
      %{uid: "c", summary: "Declined", status: "DECLINED"},
      %{summary: "Past", start_time: ~U[2020-01-01 09:00:00Z]},
      %{uid: "e", summary: "Past day", end_time: ~D[2020-01-02]}
    ])

    assert UnreadEvents.verdict(integration) == :ok
  end

  test "a past start says nothing about a series", %{integration: integration} do
    sync(integration, [
      %{summary: "Rota", start_time: ~U[2020-01-01 09:00:00Z], recurrence_rule: "FREQ=DAILY"}
    ])

    assert notice(integration) =~ "“Rota”"
  end

  test "counts free events where every event blocks" do
    integration = insert_integration(all_events_busy: true)
    sync(integration, [%{uid: "a", summary: "Free", transparency: "transparent"}])

    assert notice(integration) =~ "“Free”"
  end

  test "a full read that meets none settles the notice of its calendar alone", %{
    integration: integration
  } do
    sync(integration, @work, :full, [%{summary: "At work"}])
    sync(integration, @team, :full, [%{summary: "In the team"}])
    assert notice(integration) =~ "“In the team”"

    sync(integration, @team, :full, [])
    assert notice(integration) =~ "“At work”"

    sync(integration, @work, :full, [])
    assert UnreadEvents.verdict(integration) == :ok
  end

  test "a delta adds to the notice and does not settle it", %{integration: integration} do
    sync(integration, @work, :delta, [%{summary: "Night shift"}])
    assert notice(integration) =~ "“Night shift”"

    sync(integration, @work, :delta, [])
    assert notice(integration) =~ "“Night shift”"
  end

  test "a read that was not applied changes nothing", %{integration: integration} do
    sync(integration, @work, :full, [%{summary: "Night shift"}])
    assert {:error, :timeout} = sync(integration, @work, :full, [], {:error, :timeout})
    assert notice(integration) =~ "“Night shift”"
  end

  test "says nothing about a calendar that does not block times" do
    calendars = [
      %{id: @work, path: @work, name: "Work", selected: true},
      %{id: @team, path: @team, name: "Team", selected: false}
    ]

    integration = insert_integration(calendar_list: calendars)
    sync(integration, @team, :full, [%{summary: "In the team"}])

    assert UnreadEvents.verdict(integration) == :ok
  end

  test "outside a sync nothing is remembered", %{integration: integration} do
    UnreadEvents.unparsed(:caldav, [%{summary: "Night shift"}])
    UnreadEvents.skipped(:caldav, %{calendar_integration_id: integration.id}, %{}, "odd")

    assert UnreadEvents.verdict(integration) == :ok
  end

  test "the operator hears of every one still to come, free events too", %{
    integration: integration
  } do
    InvalidEventReport.collect(fn ->
      sync(integration, [
        %{},
        %{uid: "past", end_time: ~U[2020-01-01 09:00:00Z]},
        %{summary: "No UID", start_time: DateTime.add(DateTime.utc_now(), 7, :day)},
        %{uid: "no-start", transparency: "transparent"}
      ])

      UnreadEvents.partly_read(
        :caldav,
        %{calendar_integration_id: integration.id},
        %{uid: "rota"},
        "unsupported recurrence rule"
      )
    end)

    assert_received {:send_alert, :invalid_calendar_event, payload}
    assert payload.count == 3
    assert payload.partial == 1

    assert payload.summary ==
             "3 invalid caldav calendar event(s) skipped, 1 shown on only some of their dates"

    assert payload.sample_events =~ "rota (unsupported recurrence rule)"
    refute payload.sample_events =~ "past"
    assert payload.reasons =~ "missing UID"
    assert payload.reasons =~ "no readable calendar data"
  end

  test "the operator reads of them in the daily digest, and not of events that are over", %{
    integration: integration
  } do
    with_scoped_config(:tymeslot,
      admin_alerts_impl: Tymeslot.AdminAlertDelivery.EmailNotifier,
      admin_alerts_enabled: true,
      admin_alert_email: "ops@example.com"
    )

    collect = fn events -> InvalidEventReport.collect(fn -> sync(integration, events) end) end

    collect.([%{uid: "past", end_time: ~U[2020-01-01 09:00:00Z]}])
    assert Repo.all(DigestEntrySchema) == []

    collect.([%{uid: "to come"}])
    assert [%{alert_type: "invalid_calendar_event"}] = Repo.all(DigestEntrySchema)
    assert all_enqueued(worker: EmailWorker) == []
  end

  test "recognises its own notices" do
    integration = insert_integration()
    refute UnreadEvents.notice?(nil)
    refute UnreadEvents.notice?("Access denied")

    for events <- [[%{}], [%{summary: "Night shift"}]] do
      sync(integration, events)
      {:completed, notice} = UnreadEvents.verdict(integration)
      assert UnreadEvents.notice?(notice)
    end
  end
end
