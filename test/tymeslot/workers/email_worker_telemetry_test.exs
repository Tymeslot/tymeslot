defmodule Tymeslot.Workers.EmailWorkerTelemetryTest do
  @moduledoc """
  What an `EmailWorker` run reports: the email's action, and whether the run
  delivered it, was discarded or will be retried.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.Factory

  alias Ecto.UUID
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  describe "email job telemetry" do
    setup do
      %{ref: TelemetryCapture.attach([[:tymeslot, :email, :job]])}
    end

    defp run_job(args, attempt \\ 1),
      do: EmailWorker.perform(%Oban.Job{args: args, attempt: attempt, max_attempts: 3})

    test "a delivered email is counted with its action", %{ref: ref} do
      profile = insert(:profile)
      meeting = insert(:meeting, organizer_user: profile.user, status: :cancelled)

      expect(Tymeslot.EmailServiceMock, :send_cancellation_email_to_organizer, fn _email,
                                                                                  _details ->
        {:ok, :sent}
      end)

      expect(Tymeslot.EmailServiceMock, :send_cancellation_email_to_attendee, fn _email,
                                                                                 _details ->
        {:ok, :sent}
      end)

      assert :ok =
               run_job(%{"action" => "send_cancellation_emails", "meeting_id" => meeting.id})

      assert_received {[:tymeslot, :email, :job], ^ref, %{count: 1},
                       %{action: "send_cancellation_emails", result: :delivered}}

      refute_received {[:tymeslot, :email, :job], ^ref, _, _}
    end

    test "a job given up on is discarded", %{ref: ref} do
      assert {:discard, "Meeting not found"} =
               run_job(%{"action" => "send_cancellation_emails", "meeting_id" => UUID.generate()})

      assert_received {[:tymeslot, :email, :job], ^ref, %{count: 1},
                       %{action: "send_cancellation_emails", result: :discarded}}
    end

    test "an error with attempts left is a retry, and the last attempt is discarded",
         %{ref: ref} do
      profile = insert(:profile)
      meeting = insert(:meeting, organizer_user: profile.user, status: :cancelled)

      expect(Tymeslot.EmailServiceMock, :send_cancellation_email_to_organizer, 2, fn _email,
                                                                                     _details ->
        {:error, :delivery_failed}
      end)

      expect(Tymeslot.EmailServiceMock, :send_cancellation_email_to_attendee, 2, fn _email,
                                                                                    _details ->
        {:error, :delivery_failed}
      end)

      args = %{"action" => "send_cancellation_emails", "meeting_id" => meeting.id}

      assert {:error, _reason} = run_job(args, 1)

      assert_received {[:tymeslot, :email, :job], ^ref, %{count: 1},
                       %{action: "send_cancellation_emails", result: :retrying}}

      assert {:error, _reason} = run_job(args, 3)

      assert_received {[:tymeslot, :email, :job], ^ref, %{count: 1},
                       %{action: "send_cancellation_emails", result: :discarded}}
    end

    test "an action nobody knows is counted as other, and so is a missing one", %{ref: ref} do
      assert {:discard, _reason} = run_job(%{"action" => "an-address-or-anything@example.com"})

      assert_received {[:tymeslot, :email, :job], ^ref, %{count: 1},
                       %{action: "other", result: :discarded}}

      assert {:discard, "Missing action parameter"} = run_job(%{"meeting_id" => 123})

      assert_received {[:tymeslot, :email, :job], ^ref, %{count: 1},
                       %{action: "other", result: :discarded}}
    end
  end
end
