defmodule Tymeslot.Notifications.Email.ApprovalReleaseGuestTest do
  @moduledoc "Verifies a released request's guest cancellations go out through the custom sender and retry only the guests a refusal missed."

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :bookings
  @moduletag sync: :app_env

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.EmailSendingTestHelpers
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    with_config(:tymeslot, custom_sender_enabled: true, email_service_module: EmailServiceMock)
    owner = insert(:user)

    settings =
      Repo.insert!(
        struct!(
          %SendingIdentitySchema{
            user_id: owner.id,
            host: "smtp.customer.example",
            port: 587,
            security: :starttls,
            from_address: "bookings@customer.example",
            from_name: "Customer bookings",
            enabled: true,
            revision: 1,
            tested_revision: 1,
            tested_at: DateTime.utc_now()
          },
          EmailSendingTestHelpers.encrypted_credentials(owner.id, "smtp-user", "smtp-password")
        )
      )

    %{owner: owner, settings: settings}
  end

  test "a released request's guests are told from their own job, through the custom sender",
       %{owner: owner} do
    meeting = released(owner)
    guests(meeting)
    :ok = EmailScheduler.schedule_released_guest_cancellations(meeting.id)

    expect(EmailServiceMock, :send_guest_cancellation, 2, fn _email, details ->
      assert details.email_sender.kind == :user_smtp
      {:ok, :sent}
    end)

    assert :ok = EmailWorker.perform(%{guest_job(meeting) | attempt: 1})
  end

  for reason <- [:rate_limited, :circuit_open] do
    test "a guest refused by #{reason} snoozes the job, and the retry reaches only that guest",
         %{owner: owner} do
      meeting = released(owner)
      guests(meeting)
      :ok = EmailScheduler.schedule_released_guest_cancellations(meeting.id)
      job = guest_job(meeting)

      expect(EmailServiceMock, :send_guest_cancellation, 2, fn email, details ->
        assert details.email_sender.kind == :user_smtp

        if email == "missed@example.com",
          do: {:error, unquote(reason)},
          else: {:ok, :sent}
      end)

      expect(EmailServiceMock, :send_guest_cancellation, fn "missed@example.com", _details ->
        {:ok, :sent}
      end)

      assert {:snooze, seconds} = EmailWorker.perform(%{job | attempt: 1})
      assert seconds > 0
      assert :ok = EmailWorker.perform(%{job | attempt: 2})

      # A rerun after success sends none of its already-claimed copies.
      assert :ok = EmailWorker.perform(%{job | attempt: 3})
    end
  end

  defp released(owner) do
    insert(:meeting,
      organizer_user_id: owner.id,
      status: :cancelled,
      first_announced_at: DateTime.utc_now(:second)
    )
  end

  defp guests(meeting) do
    {:ok, guests} =
      Guests.create_for_meeting(meeting.id, ["delivered@example.com", "missed@example.com"])

    guests
  end

  defp guest_job(meeting) do
    [job] =
      all_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_released_guest_cancellations", "meeting_id" => meeting.id}
      )

    job
  end
end
