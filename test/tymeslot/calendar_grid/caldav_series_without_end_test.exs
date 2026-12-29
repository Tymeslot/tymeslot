defmodule Tymeslot.CalendarGrid.CalDAVSeriesWithoutEndTest do
  @moduledoc """
  A repeating CalDAV event another client wrote with a start and no end, which
  the calendar shows as taking no time: the host stretches every occurrence of
  it, and the next sync reads back the length they gave it.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Ecto.Query
  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.CalDAVServer
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  setup :verify_on_exit!

  @work "/calendars/host/work/"

  setup do
    with_scoped_config(:tymeslot, :calendar_module, Operations)

    first_day = Date.utc_today() |> Date.add(3) |> Calendar.strftime("%Y%m%d")

    document =
      Enum.join(
        [
          "BEGIN:VCALENDAR",
          "VERSION:2.0",
          "BEGIN:VEVENT",
          "UID:standup",
          "DTSTAMP:20260101T090000Z",
          "DTSTART:#{first_day}T080000Z",
          "RRULE:FREQ=WEEKLY",
          "SUMMARY:Standup",
          "END:VEVENT",
          "END:VCALENDAR",
          ""
        ],
        "\r\n"
      )

    server = CalDAVServer.start(%{(@work <> "standup.ics") => document})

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
        calendar_list: [%{id: @work, path: @work, name: "Work", selected: true, primary: true}]
      )

    %{integration: integration}
  end

  for minutes <- [30, 60] do
    test "takes #{minutes} minutes once every occurrence is stretched to it", ctx do
      occurrence = synced_occurrence(ctx.integration)
      assert occurrence.end_at == occurrence.start_at

      times = %{
        start_at: occurrence.start_at,
        end_at: DateTime.add(occurrence.start_at, unquote(minutes), :minute)
      }

      assert {:ok, _updated} =
               Changes.update_event(ctx.integration.user_id, occurrence, times,
                 recurrence_scope: :all
               )

      stretched = synced_occurrence(ctx.integration)
      assert stretched.start_at == occurrence.start_at
      assert DateTime.diff(stretched.end_at, stretched.start_at, :minute) == unquote(minutes)
    end
  end

  # The first occurrence, as a sync caches it.
  defp synced_occurrence(integration) do
    assert :ok =
             perform_job(SyncCalDavCalendarWorker, %{
               "calendar_integration_id" => integration.id,
               "force_full_fetch" => true
             })

    Repo.one!(
      from(e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id,
        order_by: e.start_at,
        limit: 1
      )
    )
  end
end
