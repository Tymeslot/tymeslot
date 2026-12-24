defmodule Tymeslot.Notifications.Email.GuestConfirmationTest do
  use Tymeslot.DataCase, async: true

  @moduletag :workers

  import Mox
  import Tymeslot.Factory
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Infrastructure.CircuitBreakerSupervisor
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingLinks
  alias Tymeslot.Notifications.EmailHandlers
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  @refused {:error, {:recipient_rejected, "550 no such user"}}

  defp meeting_with_guests do
    meeting = insert(:meeting, organizer_email_sent: false, attendee_email_sent: false)
    {:ok, _guests} = Guests.create_for_meeting(meeting.id, ["a@example.com", "b@example.com"])
    meeting
  end

  # Once each: a retry that wrote to either again would fail the test.
  defp expect_participant_confirmations do
    expect(EmailServiceMock, :send_appointment_confirmation_to_organizer, fn _email, _details ->
      {:ok, "sent"}
    end)

    expect(EmailServiceMock, :send_appointment_confirmation_to_attendee, fn _email, _details ->
      {:ok, "sent"}
    end)
  end

  defp confirm(meeting) do
    EmailHandlers.execute_email_action("send_confirmation_emails", %{"meeting_id" => meeting.id})
  end

  defp unsent(meeting),
    do: meeting.id |> GuestQueries.list_unsent_for_meeting() |> Enum.map(& &1.email)

  describe "send_guest_confirmations (via send_confirmation_emails)" do
    # Guest confirmations are triggered as a side-effect whenever the attendee
    # confirmation needs sending.  We exercise `send_guest_confirmations/3`
    # indirectly through `execute_email_action/2` so the full handler path
    # (including DB stamp reads and writes) runs end-to-end.

    test "sends one confirmation per unsent guest with correct RSVP URLs" do
      meeting = insert(:meeting, organizer_email_sent: false, attendee_email_sent: false)
      {:ok, [g1, g2]} = Guests.create_for_meeting(meeting.id, ["a@example.com", "b@example.com"])

      expect(EmailServiceMock, :send_appointment_confirmation_to_organizer, fn _email, _details ->
        {:ok, "sent"}
      end)

      expect(EmailServiceMock, :send_appointment_confirmation_to_attendee, fn _email, _details ->
        {:ok, "sent"}
      end)

      # Expect exactly one send per guest, each with correct accept/decline URLs.
      expect(EmailServiceMock, :send_guest_confirmation, fn "a@example.com", details ->
        expected_urls = MeetingLinks.guest_rsvp_urls(g1.rsvp_token)
        assert details.guest_accept_url == expected_urls.accept_url
        assert details.guest_decline_url == expected_urls.decline_url
        {:ok, "sent"}
      end)

      expect(EmailServiceMock, :send_guest_confirmation, fn "b@example.com", details ->
        expected_urls = MeetingLinks.guest_rsvp_urls(g2.rsvp_token)
        assert details.guest_accept_url == expected_urls.accept_url
        assert details.guest_decline_url == expected_urls.decline_url
        {:ok, "sent"}
      end)

      assert :ok =
               EmailHandlers.execute_email_action("send_confirmation_emails", %{
                 "meeting_id" => meeting.id
               })

      # Both guests should now be stamped.
      unsent = GuestQueries.list_unsent_for_meeting(meeting.id)
      assert unsent == []
    end

    test "idempotency: already-stamped guests are not re-sent on a second run" do
      meeting = insert(:meeting, organizer_email_sent: false, attendee_email_sent: false)
      {:ok, [g1, _g2]} = Guests.create_for_meeting(meeting.id, ["a@example.com", "b@example.com"])

      # Pre-stamp g1 to simulate a partial previous run.
      {:ok, _guest} = GuestQueries.mark_confirmation_sent(g1, DateTime.utc_now(:second))

      # Organiser/attendee confirmations are still needed on this run.
      expect(EmailServiceMock, :send_appointment_confirmation_to_organizer, fn _email, _details ->
        {:ok, "sent"}
      end)

      expect(EmailServiceMock, :send_appointment_confirmation_to_attendee, fn _email, _details ->
        {:ok, "sent"}
      end)

      # Only the unsent guest should receive an email; verify_on_exit! enforces
      # that send_guest_confirmation is called exactly once (not twice).
      expect(EmailServiceMock, :send_guest_confirmation, fn "b@example.com", _details ->
        {:ok, "sent"}
      end)

      assert :ok =
               EmailHandlers.execute_email_action("send_confirmation_emails", %{
                 "meeting_id" => meeting.id
               })

      # Both guests stamped after successful run.
      unsent = GuestQueries.list_unsent_for_meeting(meeting.id)
      assert unsent == []
    end

    test "full idempotency: no guest emails at all when all guests are already stamped" do
      meeting = insert(:meeting, organizer_email_sent: false, attendee_email_sent: false)
      {:ok, [g1, g2]} = Guests.create_for_meeting(meeting.id, ["a@example.com", "b@example.com"])
      now = DateTime.utc_now(:second)
      {:ok, _guest1} = GuestQueries.mark_confirmation_sent(g1, now)
      {:ok, _guest2} = GuestQueries.mark_confirmation_sent(g2, now)

      expect(EmailServiceMock, :send_appointment_confirmation_to_organizer, fn _email, _details ->
        {:ok, "sent"}
      end)

      expect(EmailServiceMock, :send_appointment_confirmation_to_attendee, fn _email, _details ->
        {:ok, "sent"}
      end)

      # verify_on_exit! will fail the test if send_guest_confirmation is called.
      assert :ok =
               EmailHandlers.execute_email_action("send_confirmation_emails", %{
                 "meeting_id" => meeting.id
               })
    end

    test "a guest's failed send fails the job, and the retry invites only that guest" do
      meeting = meeting_with_guests()
      expect_participant_confirmations()

      expect(EmailServiceMock, :send_guest_confirmation, 2, fn
        "a@example.com", _details -> {:error, "smtp timeout"}
        "b@example.com", _details -> {:ok, "sent"}
      end)

      assert {:error, "Failed to send guest confirmation emails"} = confirm(meeting)
      assert unsent(meeting) == ["a@example.com"]

      expect(EmailServiceMock, :send_guest_confirmation, fn "a@example.com", _details ->
        {:ok, "sent"}
      end)

      assert :ok = confirm(meeting)
      assert unsent(meeting) == []
    end

    test "the job waits out a breaker that opens partway through the guests" do
      meeting = meeting_with_guests()
      expect_participant_confirmations()

      expect(EmailServiceMock, :send_guest_confirmation, 2, fn
        "a@example.com", _details -> {:ok, "sent"}
        "b@example.com", _details -> {:error, :circuit_open}
      end)

      {:ok, job} =
        %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
        |> EmailWorker.new()
        |> Oban.insert()

      assert {:snooze, seconds} = EmailWorker.perform(%{job | attempt: 1})
      assert seconds >= CircuitBreakerSupervisor.email_breaker_recovery_seconds()

      expect(EmailServiceMock, :send_guest_confirmation, fn "b@example.com", _details ->
        {:ok, "sent"}
      end)

      assert :ok = EmailWorker.perform(%{job | attempt: 1})
      assert unsent(meeting) == []
    end

    test "a refused guest address neither retries nor discards a job that reached the rest" do
      meeting = meeting_with_guests()
      expect_participant_confirmations()

      expect(EmailServiceMock, :send_guest_confirmation, 2, fn
        "a@example.com", _details -> @refused
        "b@example.com", _details -> {:ok, "sent"}
      end)

      assert :ok = confirm(meeting)
      assert unsent(meeting) == ["a@example.com"]
    end

    test "a refused guest address does not cost another guest their retry" do
      meeting = meeting_with_guests()
      expect_participant_confirmations()

      expect(EmailServiceMock, :send_guest_confirmation, 2, fn
        "a@example.com", _details -> @refused
        "b@example.com", _details -> {:error, :rate_limited}
      end)

      assert {:error, :rate_limited} = confirm(meeting)
    end

    test "a group seat's job retries for its guest, and not for a refused address" do
      meeting = insert(:group_meeting)
      seat = insert(:participant, meeting: meeting)

      {:ok, _guests} =
        Guests.create_for_participant(meeting.id, seat.id, ["a@example.com", "b@example.com"])

      expect(EmailServiceMock, :send_appointment_confirmation_to_attendee, fn _email, _details ->
        {:ok, "sent"}
      end)

      expect(EmailServiceMock, :send_seat_update_to_organizer, fn :booked, _email, _details ->
        {:ok, "sent"}
      end)

      expect(EmailServiceMock, :send_guest_confirmation, 2, fn
        "a@example.com", _details -> @refused
        "b@example.com", _details -> {:error, :smtp_down}
      end)

      args = %{"meeting_id" => meeting.id, "participant_id" => seat.id}
      action = "send_seat_confirmation_emails"

      assert {:error, "Failed to send seat confirmation emails"} =
               EmailHandlers.execute_email_action(action, args)

      expect(EmailServiceMock, :send_guest_confirmation, 2, fn
        "a@example.com", _details -> @refused
        "b@example.com", _details -> {:ok, "sent"}
      end)

      assert :ok = EmailHandlers.execute_email_action(action, args)
      assert unsent(meeting) == ["a@example.com"]
    end

    test "no guest emails are sent when the meeting has no guests" do
      meeting = insert(:meeting, organizer_email_sent: false, attendee_email_sent: false)

      expect(EmailServiceMock, :send_appointment_confirmation_to_organizer, fn _email, _details ->
        {:ok, "sent"}
      end)

      expect(EmailServiceMock, :send_appointment_confirmation_to_attendee, fn _email, _details ->
        {:ok, "sent"}
      end)

      # verify_on_exit! enforces send_guest_confirmation is never called.
      assert :ok =
               EmailHandlers.execute_email_action("send_confirmation_emails", %{
                 "meeting_id" => meeting.id
               })
    end

    test "a retry invites the guests a previous attempt stamped no-one for" do
      # The shape an Oban retry leaves behind: both participants were emailed
      # and stamped, then the run failed before it reached the guests.
      meeting = insert(:meeting, organizer_email_sent: true, attendee_email_sent: true)

      {:ok, [_g1, _g2]} =
        Guests.create_for_meeting(meeting.id, ["a@example.com", "b@example.com"])

      expect(EmailServiceMock, :send_guest_confirmation, fn "a@example.com", _details ->
        {:ok, "sent"}
      end)

      expect(EmailServiceMock, :send_guest_confirmation, fn "b@example.com", _details ->
        {:ok, "sent"}
      end)

      assert :ok =
               EmailHandlers.execute_email_action("send_confirmation_emails", %{
                 "meeting_id" => meeting.id
               })

      assert GuestQueries.list_unsent_for_meeting(meeting.id) == []
    end

    test "a retry that stamped the attendee still reaches the unsent guests" do
      meeting = insert(:meeting, organizer_email_sent: false, attendee_email_sent: true)
      {:ok, [g1, _g2]} = Guests.create_for_meeting(meeting.id, ["a@example.com", "b@example.com"])

      {:ok, _stamped} = GuestQueries.mark_confirmation_sent(g1, DateTime.utc_now(:second))

      expect(EmailServiceMock, :send_appointment_confirmation_to_organizer, fn _email, _details ->
        {:ok, "sent"}
      end)

      # Only the guest the previous attempt missed; verify_on_exit! fails the
      # test if the already-stamped one is emailed a second time.
      expect(EmailServiceMock, :send_guest_confirmation, fn "b@example.com", _details ->
        {:ok, "sent"}
      end)

      assert :ok =
               EmailHandlers.execute_email_action("send_confirmation_emails", %{
                 "meeting_id" => meeting.id
               })

      assert GuestQueries.list_unsent_for_meeting(meeting.id) == []
    end
  end
end
