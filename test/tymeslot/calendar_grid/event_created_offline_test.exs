defmodule Tymeslot.CalendarGrid.EventCreatedOfflineTest do
  @moduledoc """
  An event made in the calendar while its CalDAV server cannot be reached,
  from the refused create to the sync that sends it, with any edit the host
  made meanwhile.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers, only: [freeze_clock: 1]

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.CalendarGrid.EventCreation
  alias Tymeslot.CalendarGrid.EventEdit
  alias Tymeslot.Integrations.Calendar.CalDAV.OfflineQueue
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  setup :verify_on_exit!

  @client %{
    base_url: "https://caldav.example.com",
    username: "user",
    password: "pass",
    calendar_paths: ["/cal/", "/team/"],
    provider: :caldav
  }

  # The CalDAV expansion window is measured from the frozen clock, and the
  # series lies ahead of the real one too.
  @start ~U[2099-11-18 18:00:00Z]
  @finish ~U[2099-11-18 19:00:00Z]

  setup do
    freeze_clock(~U[2099-11-10 12:00:00Z])
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)

    user = insert(:user)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        base_url: "https://caldav.example.com",
        calendar_paths: ["/cal/", "/team/"]
      )

    %{user: user, integration: integration}
  end

  defp create_offline(user, integration, fields \\ %{}) do
    stub(Tymeslot.CalendarMock, :create_event, fn _event_data, _context ->
      {:error, :timeout}
    end)

    payload = %{
      creating:
        Map.merge(
          %{
            title: "Planning",
            integration_id: integration.id,
            calendar_id: nil,
            attendees: [],
            video_integration_id: nil
          },
          fields
        ),
      user_id: user.id,
      start_at: @start,
      end_at: @finish,
      timezone: "Europe/Berlin"
    }

    assert {:error, %{retry: :queued}} = EventCreation.run_create_event(payload)
    Repo.get_by!(ProviderCalendarEventSchema, calendar_integration_id: integration.id)
  end

  # A server that stores what it is sent, starting from `stored`.
  defp stub_server(stored \\ %{}) do
    test_pid = self()
    {:ok, server} = Agent.start_link(fn -> stored end)

    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      path = conn.request_path
      exists? = Agent.get(server, &Map.has_key?(&1, path))
      only_new? = Conn.get_req_header(conn, "if-none-match") == ["*"]

      cond do
        conn.method == "PUT" and only_new? == exists? ->
          Conn.send_resp(conn, 412, "")

        conn.method == "PUT" ->
          Agent.update(server, &Map.put(&1, path, body))
          send(test_pid, {:stored, path, body})
          Conn.send_resp(conn, 201, "")

        exists? ->
          conn |> Conn.put_resp_header("etag", "\"v1\"") |> Conn.send_resp(200, "")

        true ->
          Conn.send_resp(conn, 404, "")
      end
    end)
  end

  defp flush(integration), do: assert(:ok = OfflineQueue.flush(integration, @client))

  describe "the event the next sync sends" do
    test "is written as an update when the first attempt had arrived after all", ctx do
      row = create_offline(ctx.user, ctx.integration)
      stub_server(%{"/cal/#{row.uid}.ics" => "BEGIN:VCALENDAR"})

      flush(ctx.integration)

      assert_received {:stored, _path, body}
      assert body =~ "SUMMARY:Planning"
      assert %{sync_state: "synced", sync_attempts: 0} = Repo.reload!(row)
    end
  end

  describe "an edit made before the event is on the server" do
    setup %{user: user, integration: integration} do
      %{row: create_offline(user, integration)}
    end

    # The server answers again, so a write sent now would find no event.
    defp edit(ctx, changes) do
      event = ProviderCalendarEventSchema.to_calendar_event(ctx.row)
      EventEdit.update_event(ctx.user.id, event, changes)
    end

    test "is sent with the event, which a sync is asked for", ctx do
      deny(Tymeslot.CalendarMock, :update_event, 3)

      assert {:error, %{retry: :queued}} = edit(ctx, %{summary: "Planning moved"})
      assert %{sync_state: "locally_created"} = Repo.reload!(ctx.row)

      assert_enqueued(
        worker: SyncCalDavCalendarWorker,
        args: %{"calendar_integration_id" => ctx.integration.id}
      )

      stub_server()
      flush(ctx.integration)

      assert_received {:stored, _path, body}
      assert body =~ "SUMMARY:Planning moved"
      assert Repo.reload!(ctx.row).sync_state == "synced"
    end

    test "reaches an event whose create had arrived unanswered", ctx do
      assert {:error, %{retry: :queued}} = edit(ctx, %{summary: "Moved"})
      stub_server(%{"/cal/#{ctx.row.uid}.ics" => "BEGIN:VCALENDAR"})

      flush(ctx.integration)

      assert_received {:stored, _path, body}
      assert body =~ "SUMMARY:Moved"
      assert Repo.reload!(ctx.row).sync_state == "synced"
    end
  end
end
