defmodule Tymeslot.CalendarGrid.EventDeletedElsewhereTest do
  @moduledoc """
  An event made in the calendar grid that its host then deletes in another
  client, and changes in the grid before a sync has heard of it, while the
  CalDAV server gives no answer. The queued change must not bring it back.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.CalDAVServer
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarGrid.EventCreation
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  setup :verify_on_exit!

  @work "/calendars/host/work/"

  setup do
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    server = CalDAVServer.start(%{})

    stub(HTTPClientMock, :request, fn method, url, body, _headers, _opts ->
      CalDAVAccountStub.answer(
        %{calendars: [@work], resources: CalDAVServer.by_collection(server)},
        method,
        url,
        body
      )
    end)

    integration =
      insert(:calendar_integration,
        user: insert(:user),
        provider: "caldav",
        base_url: "https://caldav.example.com",
        calendar_paths: [@work],
        default_booking_calendar_id: @work,
        calendar_list: [%{id: @work, path: @work, name: "Work", selected: true, primary: true}]
      )

    start_at = DateTime.add(DateTime.utc_now(:second), 3, :day)

    assert {:ok, _created} =
             EventCreation.run_create_event(%{
               creating: %{
                 title: "Planning",
                 integration_id: integration.id,
                 calendar_id: @work,
                 attendees: []
               },
               user_id: integration.user_id,
               start_at: start_at,
               end_at: DateTime.add(start_at, 1, :hour),
               timezone: "Europe/Berlin"
             })

    assert [href] = CalDAVServer.hrefs(server)
    store_other_event(server, DateTime.add(start_at, 1, :day))
    %{server: server, integration: integration, href: href}
  end

  test "stays deleted by the sync that sends the queued change", ctx do
    assert :ok = sync(ctx.integration)
    CalDAVServer.remove(ctx.server, ctx.href)

    CalDAVServer.script(ctx.server, :put, List.duplicate({:lost, 503}, 8))
    Changes.update_event(ctx.integration.user_id, row(ctx.integration), %{summary: "Renamed"})
    assert %{sync_state: "locally_modified", summary: "Renamed"} = row(ctx.integration)

    CalDAVServer.script(ctx.server, :put, [])
    assert :ok = sync(ctx.integration)

    assert CalDAVServer.hrefs(ctx.server) == [@work <> "dentist.ics"]
    assert cached(ctx.integration) == ["Dentist"]
  end

  # A calendar that lists nothing at all is taken for a failed read, so the
  # host has something else in it.
  defp store_other_event(server, start_time) do
    CalDAVServer.store(
      server,
      @work <> "dentist.ics",
      Enum.join(
        [
          "BEGIN:VCALENDAR",
          "VERSION:2.0",
          "BEGIN:VEVENT",
          "UID:dentist",
          "DTSTAMP:20260101T090000Z",
          "DTSTART:#{Calendar.strftime(start_time, "%Y%m%dT%H%M%SZ")}",
          "DURATION:PT30M",
          "SUMMARY:Dentist",
          "END:VEVENT",
          "END:VCALENDAR",
          ""
        ],
        "\r\n"
      )
    )
  end

  defp row(integration) do
    Repo.get_by!(ProviderCalendarEventSchema,
      calendar_integration_id: integration.id,
      created_by_tymeslot: true
    )
  end

  defp cached(integration) do
    ProviderCalendarEventSchema
    |> Repo.all()
    |> Enum.filter(&(&1.calendar_integration_id == integration.id))
    |> Enum.map(& &1.summary)
  end

  defp sync(integration) do
    perform_job(SyncCalDavCalendarWorker, %{
      "calendar_integration_id" => integration.id,
      "force_full_fetch" => true
    })
  end
end
