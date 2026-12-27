defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.UnreadEventsTest do
  @moduledoc """
  A CalDAV sync that meets events it cannot read completes, and leaves the
  owner a notice that stays until a full read finds none.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar

  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.BusyTimeHelpers, only: [document: 1]
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Shared.StoredReason
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @no_start ["UID:broken", "DTSTART:next tuesday", "SUMMARY:Night shift"]
  @hourly [
    "UID:hourly",
    "DTSTART:20260105T090000Z",
    "DTEND:20260105T091000Z",
    "RRULE:FREQ=HOURLY",
    "SUMMARY:Medication"
  ]

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    :ok
  end

  defp integration(attrs) do
    path = path1()

    insert(
      :calendar_integration,
      [
        provider: "caldav",
        calendar_paths: [path],
        calendar_list: [%{id: path, path: path, name: "Own", selected: true}]
      ] ++ attrs
    )
  end

  defp answer(body) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      conn
      |> Conn.put_resp_header("content-type", "application/xml")
      |> Conn.send_resp(207, body)
    end)
  end

  defp notice_after_sync(integration) do
    assert :ok =
             perform_job(SyncCalDavCalendarWorker, %{"calendar_integration_id" => integration.id})

    sync_error = Repo.reload!(integration).sync_error
    sync_error && StoredReason.translate(sync_error)
  end

  test "a full read names an unread event until one finds none" do
    integration = integration(caldav_sync_tier: 3)
    good = {"#{path1()}good.ics", future_ical("good")}

    answer(caldav_report_xml([good, {"#{path1()}broken.ics", document([@no_start])}]))
    assert notice_after_sync(integration) =~ "“Night shift”"
    assert notice_after_sync(integration) =~ "“Night shift”"

    answer(caldav_report_xml([good]))
    assert notice_after_sync(integration) == nil
  end

  test "a full read tells of a resource nothing can be made of" do
    integration = integration(caldav_sync_tier: 3)

    answer(
      caldav_report_xml([
        {"#{path1()}good.ics", future_ical("good")},
        {"#{path1()}broken.ics", "not a calendar"}
      ])
    )

    assert notice_after_sync(integration) =~ "could not read some events or dates"
  end

  test "an event listed without its data and then read by href is not one of them" do
    integration = integration(caldav_sync_tier: 3)
    href = "#{path1()}withheld.ics"

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      data = if body =~ "calendar-multiget", do: future_ical("withheld"), else: ""

      conn
      |> Conn.put_resp_header("content-type", "application/xml")
      |> Conn.send_resp(207, caldav_report_xml(href, data))
    end)

    assert notice_after_sync(integration) == nil
    assert [%{uid: "withheld"}] = Repo.all(ProviderCalendarEventSchema)
  end

  test "a series whose rule is not followed is named, and logged once however many dates it has" do
    LogCapture.attach(scope: :test)
    integration = integration(caldav_sync_tier: 3)

    by_week = [
      "UID:weeks",
      "DTSTART:20260105T090000Z",
      "RRULE:FREQ=DAILY;BYWEEKNO=20",
      "SUMMARY:Rota"
    ]

    answer(caldav_report_xml("#{path1()}weeks.ics", document([by_week])))

    assert notice_after_sync(integration) =~ "“Rota”"
    assert Repo.aggregate(ProviderCalendarEventSchema, :count) > 1

    logged = Enum.filter(LogCapture.drain(), &(inspect(&1) =~ "only some of its dates"))
    assert [event] = logged
    assert inspect(event) =~ "unsupported recurrence rule parts: BYWEEKNO"
  end

  for {what, vevent, title} <- [
        {"an event that cannot be read", @no_start, "Night shift"},
        {"a series whose rule is not followed", @hourly, "Medication"}
      ] do
    test "a delta names #{what}, and the next one keeps the notice" do
      integration = integration(caldav_sync_tier: 1, caldav_sync_tokens: %{path1() => "token-1"})
      href = "#{path1()}changed.ics"

      answer(sync_collection_xml(href, document([unquote(vevent)]), "token-2"))
      assert notice_after_sync(integration) =~ unquote(title)

      answer(sync_collection_xml(href, future_ical("good"), "token-3"))
      assert notice_after_sync(integration) =~ unquote(title)
    end
  end
end
