defmodule Tymeslot.Workers.SyncIcsCalendarRefreshTest do
  @moduledoc """
  The owner's Refresh of a subscribed feed beside the sweep's own job: how
  repeated requests fold into one, and that the sweep asks only for changes
  where a Refresh reads the whole feed, since owners ask because they believe
  something is missing.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  @moduletag :workers
  @moduletag :calendar

  setup do
    integration =
      insert(:calendar_integration,
        provider: "ics_url",
        base_url: "https://feeds.example.com",
        username_encrypted: nil,
        password_encrypted: nil,
        subscription_url_encrypted: Encryption.encrypt("https://feeds.example.com/basic.ics")
      )

    %{integration: integration}
  end

  describe "enqueue/1" do
    test "enqueues one sync, and a repeat request folds into it", %{
      integration: integration
    } do
      assert {:ok, %Oban.Job{}} = SyncIcsCalendarWorker.enqueue(integration.id)
      assert {:ok, %Oban.Job{conflict?: true}} = SyncIcsCalendarWorker.enqueue(integration.id)

      assert [%Oban.Job{args: %{"calendar_integration_id" => id}}] =
               all_enqueued(worker: SyncIcsCalendarWorker)

      assert id == integration.id
    end

    # Four waits of 14 minutes in all, and five fetches that each ran into the
    # 30-second timeout.
    test "the sweep's job folds into a refresh still on its last retry", %{
      integration: integration
    } do
      args = %{"calendar_integration_id" => integration.id}

      args
      |> SyncIcsCalendarWorker.new()
      |> Changeset.change(
        state: "retryable",
        inserted_at: DateTime.add(DateTime.utc_now(), -(840 + 150), :second)
      )
      |> Repo.insert!()

      assert {:ok, %Oban.Job{conflict?: true}} = Oban.insert(SyncIcsCalendarWorker.new(args))
    end
  end

  test "a requested refresh reads the whole feed, where the sweep's job asks for changes", %{
    integration: integration
  } do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)

    test_pid = self()

    ReqTest.stub(:tymeslot_http, fn conn ->
      send(test_pid, {:asked_for, Conn.get_req_header(conn, "if-none-match")})
      conn |> Conn.put_resp_header("etag", ~s("v1")) |> Conn.send_resp(200, feed())
    end)

    sweep = %{"calendar_integration_id" => integration.id}
    assert :ok = perform_job(SyncIcsCalendarWorker, sweep)
    assert_received {:asked_for, []}

    assert :ok = perform_job(SyncIcsCalendarWorker, sweep)
    assert_received {:asked_for, [~s("v1")]}

    {:ok, %Oban.Job{args: requested}} = SyncIcsCalendarWorker.enqueue(integration.id)
    assert :ok = perform_job(SyncIcsCalendarWorker, requested)
    assert_received {:asked_for, []}
  end

  defp feed do
    start = DateTime.add(DateTime.utc_now(), 1, :day)
    at = &Calendar.strftime(&1, "%Y%m%dT%H%M%SZ")

    """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:event@example.com
    DTSTART:#{at.(start)}
    DTEND:#{at.(DateTime.add(start, 1, :hour))}
    SUMMARY:Event
    END:VEVENT
    END:VCALENDAR
    """
  end
end
