defmodule Tymeslot.Workers.CalendarEventWorker.CaldavRefusalTest do
  @moduledoc """
  A booking's write that a CalDAV server refuses with a 403, from the job to
  the server: only the HTTP boundary is stubbed.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Runtime.EventOperations
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  @path "/dav/calendars/jo/personal/"

  setup do
    with_scoped_config(:tymeslot,
      http_client_module: Tymeslot.Infrastructure.HTTPClient,
      calendar_module: Tymeslot.Integrations.Calendar.Runtime.Operations
    )

    ReqTest.stub(:tymeslot_http, fn conn -> Conn.resp(conn, 403, "Forbidden") end)

    integration =
      insert(:calendar_integration,
        provider: "caldav",
        base_url: "https://dav.example.com",
        username_encrypted: Encryption.encrypt("jo"),
        password_encrypted: Encryption.encrypt("secret"),
        calendar_paths: [@path],
        default_booking_calendar_id: @path,
        calendar_list: [%{id: @path, path: @path, name: "Personal", selected: true}]
      )

    insert(:profile, user: integration.user, primary_calendar_integration_id: integration.id)

    meeting =
      insert(:meeting,
        organizer_user_id: integration.user_id,
        calendar_integration_id: integration.id,
        calendar_path: @path
      )

    %{integration: integration, meeting: meeting}
  end

  test "ends the job on its first run, keeps the write for the next sync and tells the host",
       ctx do
    assert {:discard, "Calendar refused the request"} =
             perform_job(CalendarEventWorker, %{
               "action" => "create",
               "meeting_id" => ctx.meeting.id
             })

    assert {:ok, %{sync_state: "locally_created"}} =
             ProviderCalendarEventQueries.get_by_uid(ctx.integration.id, ctx.meeting.calendar_uid)

    assert_enqueued(
      worker: EmailWorker,
      args: %{
        "action" => "send_calendar_sync_error",
        "meeting_id" => ctx.meeting.id,
        "error_reason" => "refused"
      }
    )
  end

  # Somebody is watching a write of their own, and is told what the server said.
  test "a write nobody booked keeps the server's own reason", ctx do
    event = %{
      uid: "grid-event-1",
      summary: "Lunch",
      start_time: ctx.meeting.start_time,
      end_time: ctx.meeting.end_time
    }

    assert {:error, :forbidden} =
             EventOperations.create_event(event, {ctx.integration.id, ctx.integration.user_id})
  end
end
