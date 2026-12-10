defmodule Tymeslot.Workers.WebhookWorkerTest do
  use Tymeslot.DataCase, async: true

  @moduletag :workers

  use Oban.Testing, repo: Tymeslot.Repo
  import Ecto.Query, only: [where: 2]
  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Oban.Job
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Test.ProcessAccessChecker
  alias Tymeslot.Webhooks.MeetingSnapshot
  alias Tymeslot.Webhooks.WebhookDeliverySchema
  alias Tymeslot.Webhooks.WebhookSchema
  alias Tymeslot.Workers.WebhookWorker
  alias TymeslotWeb.Endpoint

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      environment: :test
    )

    :ok
  end

  describe "perform/1 - input validation" do
    test "discards job when webhook_id is missing" do
      meeting = insert(:meeting)

      assert {:discard, "Missing required parameters"} =
               perform_job(WebhookWorker, %{
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })
    end

    test "discards job when meeting_id is missing" do
      webhook = insert(:webhook)

      assert {:discard, "Missing required parameters"} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created"
               })
    end

    test "discards job when event_type is missing" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      assert {:discard, "Missing required parameters"} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "meeting_id" => meeting.id
               })
    end

    test "discards job with completely empty args" do
      assert {:discard, "Missing required parameters"} = perform_job(WebhookWorker, %{})
    end
  end

  describe "perform/1 - rescued jobs" do
    # A job the Oban lifeline re-runs after its post went out must not post
    # again; the Mox expectation fails the test on a second request.
    test "posts once across a rescue, carrying the job id as the delivery id" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      job =
        persisted_job(WebhookWorker, %{
          "webhook_id" => webhook.id,
          "event_type" => "meeting.created",
          "meeting_id" => meeting.id
        })

      expected_id = Integer.to_string(job.id)

      expect(Tymeslot.HTTPClientMock, :post, 1, fn _url, _body, headers, _opts ->
        assert {"X-Tymeslot-Delivery-Id", ^expected_id} =
                 List.keyfind(headers, "X-Tymeslot-Delivery-Id", 0)

        {:ok, %Req.Response{status: 200, body: "OK"}}
      end)

      assert :ok = WebhookWorker.perform(job)
      assert :ok = WebhookWorker.perform(job)
    end

    test "a retry after a failed post sends the same delivery id again" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)
      test_pid = self()

      job =
        persisted_job(WebhookWorker, %{
          "webhook_id" => webhook.id,
          "event_type" => "meeting.created",
          "meeting_id" => meeting.id
        })

      expect(Tymeslot.HTTPClientMock, :post, 2, fn _url, _body, headers, _opts ->
        send(test_pid, {:delivery_id, List.keyfind(headers, "X-Tymeslot-Delivery-Id", 0)})
        {:ok, %Req.Response{status: 503, body: "busy"}}
      end)

      assert {:error, {:http_error, 503}} = WebhookWorker.perform(job)
      assert {:error, {:http_error, 503}} = WebhookWorker.perform(%{job | attempt: 2})

      expected = {"X-Tymeslot-Delivery-Id", Integer.to_string(job.id)}
      assert_received {:delivery_id, ^expected}
      assert_received {:delivery_id, ^expected}
    end
  end

  describe "perform/1 - successful delivery" do
    test "delivers webhook successfully and records the outcome" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      expect_http_success()

      assert :ok =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      # Verify success was recorded
      updated_webhook = Repo.get(WebhookSchema, webhook.id)
      assert updated_webhook.last_triggered_at
      assert updated_webhook.last_status == "success"

      # Verify delivery log
      delivery = Repo.one(WebhookDeliverySchema)
      assert delivery.webhook_id == webhook.id
      assert delivery.response_status == 200
      assert delivery.delivered_at
    end

    test "carries the meeting's guests to the endpoint" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      {:ok, _guests} = Guests.create_for_meeting(meeting.id, ["colleague@example.com"])

      expect(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
        guests = body |> Jason.decode!() |> get_in(["data", "meeting", "guests"])

        assert [%{"email" => "colleague@example.com", "status" => "pending"}] = guests

        {:ok, %{status: 200, body: "ok"}}
      end)

      assert :ok =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })
    end

    test "carries the booking page the meeting was booked through" do
      profile = insert(:profile, username: "joern-14")
      page = insert(:booking_page, profile: profile, name: "Einfach ISO", slug: "einfachiso")
      meeting = insert(:meeting, organizer_user_id: profile.user_id, booking_page_id: page.id)
      webhook = insert(:webhook)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
        booking_page = body |> Jason.decode!() |> get_in(["data", "meeting", "booking_page"])

        assert booking_page == %{
                 "name" => "Einfach ISO",
                 "slug" => "einfachiso",
                 "url" => Endpoint.url() <> "/joern-14/einfachiso"
               }

        {:ok, %{status: 200, body: "ok"}}
      end)

      assert :ok =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })
    end

    test "sends a null booking page for a booking through the host's own page" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
        meeting_data = body |> Jason.decode!() |> get_in(["data", "meeting"])
        assert Map.fetch!(meeting_data, "booking_page") == nil
        {:ok, %{status: 200, body: "ok"}}
      end)

      assert :ok =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })
    end

    test "records the failure when the remote endpoint responds with a 5xx error" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 500, body: "Error"}}
      end)

      assert {:error, {:http_error, 500}} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      # Shown as the last status; counted only once the delivery ends
      updated_webhook = Repo.get(WebhookSchema, webhook.id)
      assert updated_webhook.last_status =~ "failed"
      assert updated_webhook.failure_count == 0

      # Verify delivery log - 500 is still a delivery
      delivery = Repo.one(WebhookDeliverySchema)
      assert delivery.response_status == 500
      assert delivery.delivered_at
    end

    test "records the failure and does not set delivered_at when the connection times out" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:error, %{reason: :timeout}}
      end)

      assert {:error, reason} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      assert inspect(reason) =~ "timeout"

      delivery = Repo.one(WebhookDeliverySchema)
      assert delivery.error_message =~ "timeout"
      refute delivery.delivered_at
    end

    test "discards job if webhook or meeting not found" do
      assert {:discard, "Webhook or meeting not found"} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => 999_999,
                 "event_type" => "meeting.created",
                 "meeting_id" => UUID.generate()
               })
    end

    test "discards job if webhook is disabled" do
      meeting = insert(:meeting)
      webhook = insert(:webhook, is_active: false)

      assert {:discard, "Webhook is disabled"} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })
    end

    test "truncates very large response bodies to avoid database bloat" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      # Response larger than 5000 character limit
      huge_body = String.duplicate("x", 10_000)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 200, body: huge_body}}
      end)

      assert :ok =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      delivery = Repo.one(WebhookDeliverySchema)
      assert String.length(delivery.response_body) <= 5000 + 20
      # +20 for "... (truncated)"
      assert String.ends_with?(delivery.response_body, "... (truncated)")
    end

    test "handles non-UTF8 response bodies without crashing" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      # Binary data that's not valid UTF-8
      binary_body = <<0xFF, 0xFE, 0xFD, 0xFC>>

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 200, body: binary_body}}
      end)

      assert :ok =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      # Should not crash, response should be stored in an inspected format
      delivery = Repo.one(WebhookDeliverySchema)
      assert delivery.response_body == ~S("\xFF\xFE\xFD\xFC")
    end
  end

  describe "perform/1 - circuit breaker" do
    test "records a retried failure as the last status without counting it" do
      meeting = insert(:meeting)
      webhook = insert(:webhook, failure_count: 0)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 500, body: "Internal Server Error"}}
      end)

      assert {:error, {:http_error, 500}} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      updated_webhook = Repo.get(WebhookSchema, webhook.id)
      assert updated_webhook.failure_count == 0
      assert updated_webhook.last_status == "failed: HTTP 500"
    end

    test "counts a delivery that fails on its last attempt" do
      meeting = insert(:meeting)
      webhook = insert(:webhook, failure_count: 0)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 500, body: "Internal Server Error"}}
      end)

      assert {:error, {:http_error, 500}} =
               perform_job(
                 WebhookWorker,
                 %{
                   "webhook_id" => webhook.id,
                   "event_type" => "meeting.created",
                   "meeting_id" => meeting.id
                 },
                 attempt: 8
               )

      updated_webhook = Repo.get(WebhookSchema, webhook.id)
      assert updated_webhook.failure_count == 1
      assert updated_webhook.last_status == "failed: HTTP 500"
    end

    test "counts a transport error only on the last attempt" do
      meeting = insert(:meeting)
      webhook = insert(:webhook, failure_count: 0)

      args = %{
        "webhook_id" => webhook.id,
        "event_type" => "meeting.created",
        "meeting_id" => meeting.id
      }

      expect(Tymeslot.HTTPClientMock, :post, 2, fn _url, _body, _headers, _opts ->
        {:error, %Req.TransportError{reason: :econnrefused}}
      end)

      assert {:error, _reason} = perform_job(WebhookWorker, args, attempt: 1)
      assert Repo.get(WebhookSchema, webhook.id).failure_count == 0

      assert {:error, _reason} = perform_job(WebhookWorker, args, attempt: 8)
      assert Repo.get(WebhookSchema, webhook.id).failure_count == 1
    end

    test "resets failure count to zero on a successful delivery" do
      meeting = insert(:meeting)
      webhook = insert(:webhook, failure_count: 5)

      expect_http_success()

      assert :ok =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      updated_webhook = Repo.get(WebhookSchema, webhook.id)
      assert updated_webhook.failure_count == 0
      assert updated_webhook.last_status == "success"
    end

    test "automatically disables the webhook after 10 consecutive failed deliveries" do
      meeting = insert(:meeting)
      # Webhook already has 9 failed deliveries; this one fails on its last
      # attempt and is the 10th
      webhook = insert(:webhook, failure_count: 9)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 500, body: "Persistent failure"}}
      end)

      assert {:error, {:http_error, 500}} =
               perform_job(
                 WebhookWorker,
                 %{
                   "webhook_id" => webhook.id,
                   "event_type" => "meeting.created",
                   "meeting_id" => meeting.id
                 },
                 attempt: 8
               )

      updated_webhook = Repo.get(WebhookSchema, webhook.id)
      assert updated_webhook.failure_count == 10
      refute updated_webhook.is_active
      assert updated_webhook.disabled_at
      assert updated_webhook.disabled_reason =~ "Too many consecutive failures"
    end

    test "discards the job when feature access is revoked between scheduling and execution" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      # Simulate the user's plan being revoked after the job was scheduled
      with_scoped_config(
        :tymeslot,
        :feature_access_checker,
        Tymeslot.Workers.WebhookWorkerTest.DenyAccessChecker
      )

      # HTTP client must not be called; the job should be discarded before reaching delivery
      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts ->
        flunk("HTTP client should not be called when access is revoked")
      end)

      assert {:discard, "Insufficient plan"} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      # Like the chat channels, the webhook is left on, to resume with the plan.
      assert %{is_active: true, disabled_at: nil, disabled_reason: nil} =
               Repo.get!(WebhookSchema, webhook.id)
    end

    test "discards the job when automations are switched off for the instance" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      with_scoped_config(:tymeslot, :feature_access_checker, ProcessAccessChecker)
      ProcessAccessChecker.answer({:error, :feature_disabled})

      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts -> :unused end)

      assert {:discard, "Automations are switched off"} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      assert Repo.get!(WebhookSchema, webhook.id).is_active
    end
  end

  describe "schedule_delivery/3" do
    test "enqueues an Oban job with the correct arguments" do
      meeting_id = UUID.generate()
      assert :ok = WebhookWorker.schedule_delivery(123, "meeting.created", meeting_id)

      assert_enqueued(
        worker: WebhookWorker,
        args: %{
          "webhook_id" => 123,
          "event_type" => "meeting.created",
          "meeting_id" => meeting_id
        }
      )
    end
  end

  describe "seat deliveries" do
    test "each seat of a meeting is its own job, and a seat is not scheduled twice" do
      meeting_id = UUID.generate()
      [first, second] = [UUID.generate(), UUID.generate()]

      for participant_id <- [first, second, first] do
        assert :ok =
                 WebhookWorker.schedule_delivery(
                   123,
                   "meeting.created",
                   meeting_id,
                   nil,
                   participant_id
                 )
      end

      assert all_enqueued(worker: WebhookWorker)
             |> Enum.map(& &1.args["participant_id"])
             |> Enum.sort() == Enum.sort([first, second])
    end

    test "discards a seat delivery whose participant is not on the meeting" do
      meeting = insert(:group_meeting)
      elsewhere = insert(:participant, meeting: insert(:group_meeting))
      webhook = insert(:webhook)

      assert {:discard, "Webhook or meeting not found"} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id,
                 "participant_id" => elsewhere.id
               })
    end
  end

  describe "schedule_delivery/4" do
    test "carries the snapshot through to the enqueued job's args" do
      meeting_id = UUID.generate()
      snapshot = %{"status" => "awaiting_approval"}

      assert :ok =
               WebhookWorker.schedule_delivery(123, "meeting.requested", meeting_id, snapshot)

      assert_enqueued(
        worker: WebhookWorker,
        args: %{
          "webhook_id" => 123,
          "event_type" => "meeting.requested",
          "meeting_id" => meeting_id,
          "snapshot" => snapshot
        }
      )
    end

    test "a later event is not swallowed by a delivery that already ran" do
      meeting_id = UUID.generate()
      snapshot = %{"status" => "confirmed"}

      assert :ok =
               WebhookWorker.schedule_delivery(123, "meeting.rescheduled", meeting_id, snapshot)

      complete_jobs(WebhookWorker)

      assert :ok =
               WebhookWorker.schedule_delivery(123, "meeting.rescheduled", meeting_id, snapshot)

      assert job_count(WebhookWorker) == 2
    end

    # The snapshot is replayed at delivery, so a waiting delivery cannot
    # stand in for an event that asserts a different state.
    test "a waiting delivery with another snapshot does not absorb a new event" do
      meeting_id = UUID.generate()

      assert :ok =
               WebhookWorker.schedule_delivery(123, "meeting.rescheduled", meeting_id, %{
                 "status" => "awaiting_approval"
               })

      assert :ok =
               WebhookWorker.schedule_delivery(123, "meeting.rescheduled", meeting_id, %{
                 "status" => "confirmed"
               })

      assert job_count(WebhookWorker) == 2
    end

    test "a waiting delivery with the same snapshot absorbs a duplicate" do
      meeting_id = UUID.generate()
      snapshot = %{"status" => "confirmed"}

      assert :ok =
               WebhookWorker.schedule_delivery(123, "meeting.rescheduled", meeting_id, snapshot)

      assert :ok =
               WebhookWorker.schedule_delivery(123, "meeting.rescheduled", meeting_id, snapshot)

      assert job_count(WebhookWorker) == 1
    end

    test "omits the snapshot key entirely when none is given, same as schedule_delivery/3" do
      meeting_id = UUID.generate()

      assert :ok = WebhookWorker.schedule_delivery(123, "meeting.created", meeting_id)

      assert_enqueued(
        worker: WebhookWorker,
        args: %{
          "webhook_id" => 123,
          "event_type" => "meeting.created",
          "meeting_id" => meeting_id
        }
      )

      [job] = all_enqueued(worker: WebhookWorker)
      refute Map.has_key?(job.args, "snapshot")
    end
  end

  describe "perform/1 - replays the dispatch-time snapshot on retry" do
    test "reports the status the event asserted, not the meeting's current status" do
      meeting = insert(:meeting, status: :awaiting_approval)
      webhook = insert(:webhook)
      snapshot = MeetingSnapshot.snapshot(meeting)

      # Simulates the host declining the request before a retried delivery of
      # the original meeting.requested job runs.
      meeting
      |> Changeset.change(status: :cancelled, decline_reason: "Not a fit")
      |> Repo.update!()

      expect(Tymeslot.HTTPClientMock, :post, fn _url, body, _headers, _opts ->
        meeting_data = body |> Jason.decode!() |> get_in(["data", "meeting"])

        assert meeting_data["status"] == "awaiting_approval"
        refute Map.has_key?(meeting_data, "decline")

        {:ok, %{status: 200, body: "ok"}}
      end)

      assert :ok =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.requested",
                 "meeting_id" => meeting.id,
                 "snapshot" => snapshot
               })
    end

    test "falls back to the live meeting for a job enqueued before snapshots existed" do
      meeting = insert(:meeting, status: :confirmed)
      webhook = insert(:webhook)

      expect_http_success()

      assert :ok =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })
    end
  end

  # Marks every job of `worker` completed, as a delivery that already ran.
  defp complete_jobs(worker) do
    Repo.update_all(
      where(Job, worker: ^inspect(worker)),
      set: [state: "completed", completed_at: DateTime.utc_now()]
    )
  end

  defp job_count(worker) do
    Repo.aggregate(where(Job, worker: ^inspect(worker)), :count)
  end
end

# Minimal access checker that always denies, used for the revocation test
defmodule Tymeslot.Workers.WebhookWorkerTest.DenyAccessChecker do
  @moduledoc false

  @spec check_access(any(), atom()) :: {:error, :insufficient_plan}
  def check_access(_user_id, _feature), do: {:error, :insufficient_plan}
end
