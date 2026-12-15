defmodule Tymeslot.Emails.EmailActionsTest do
  use ExUnit.Case, async: true

  @moduletag :emails

  alias Tymeslot.Emails.EmailActions
  alias Tymeslot.Notifications.Email.Handler
  alias Tymeslot.Workers.EmailWorker

  # The names are stored in queued jobs. Renaming one strands every job queued
  # under the old name, so a change to this list must be deliberate.
  @names ~w(
    send_account_deletion_notice send_account_invitation send_admin_alert send_admin_alert_digest
    send_booking_approval_nudge send_booking_email_verification send_booking_request_emails send_booking_request_outcome
    send_calendar_invitation send_calendars_removed_notification send_cancellation_emails
    send_confirmation_emails send_email_change_confirmations send_email_change_notification
    send_email_change_verification send_email_verification send_end_change_emails
    send_event_update_notification send_guest_invitations send_integration_paused_notification
    send_integration_reauth_notification send_integration_unhealthy_notification
    send_no_password_to_reset send_password_reset send_poll_deadline_reminders
    send_poll_host_nudge send_reminder_emails send_reschedule_emails send_reschedule_request
    send_reschedule_request_expired send_reschedule_request_lapsed
    send_reschedule_request_unanswered send_seat_cancellation_emails send_seat_confirmation_emails
    send_seat_meeting_cancellation send_seat_reminder send_seat_reschedule_emails
    send_seat_reschedule_request send_signup_attempt_notice send_social_signup_confirmation
    send_video_room_creation_error_notification send_video_link_emails
    send_poll_vote_digest send_poll_participant_link send_poll_vote_receipt
    send_poll_invitation
    send_poll_new_times send_poll_cancelled
    send_seat_session_moved send_seat_email_verification send_seat_slot_revived
    send_registration_closed send_booking_link_email
    send_custom_sender_failing send_custom_sender_changed send_bookings_refused_by_sending_limit
    send_series_confirmation send_series_cancellation send_series_request
    send_series_request_outcome send_series_request_nudge
    send_released_guest_cancellations send_external_booking_change send_calendar_sync_error
  )

  # The emails that are dropped unsent once the moment they carry has passed.
  # Adding one here, or a new action that should be here, is a decision about
  # when its news expires. The reschedule request carries none: its deadline
  # moves with the meeting, so its handler reads it from the meeting.
  @time_bound ~w(
    send_reminder_emails send_seat_reminder
    send_reschedule_request_lapsed send_reschedule_request_unanswered
    send_booking_request_emails send_booking_approval_nudge send_booking_request_outcome
    send_series_request send_series_request_nudge send_series_request_outcome
    send_poll_deadline_reminders
  )

  test "every action keeps the name jobs are already queued under" do
    assert Enum.sort(EmailActions.names()) == Enum.sort(@names)
  end

  test "exactly the time-bound actions require the moment their news stops mattering" do
    time_bound =
      Enum.filter(EmailActions.names(), fn name ->
        {:ok, fields} = EmailActions.required_fields(name)
        "relevant_until" in fields
      end)

    assert Enum.sort(time_bound) == Enum.sort(@time_bound)
  end

  describe "relevant?/2" do
    @now ~U[2026-11-21 12:00:00Z]

    test "is true up to the moment and false after it" do
      assert EmailActions.relevant?(%{"relevant_until" => "2026-11-21T12:00:00Z"}, @now)
      refute EmailActions.relevant?(%{"relevant_until" => "2026-11-21T11:59:59Z"}, @now)
    end

    test "is true for a job with no moment, or one written before the arg existed" do
      assert EmailActions.relevant?(%{"relevant_until" => nil}, @now)
      assert EmailActions.relevant?(%{"meeting_id" => "m"}, @now)
    end
  end

  test "every action names a handler that exists, with the arity its tag says" do
    missing =
      for name <- EmailActions.names(),
          {:ok, handler} = EmailActions.handler(name),
          not exported?(handler),
          do: {name, handler}

    assert missing == []
  end

  # `EmailHandlers.expected_discard?/1` asks exactly these modules, so one
  # missing from the list, or not answering, would have its expected discards
  # recorded as faults.
  test "handler_modules/0 lists every handler module once, each a Handler" do
    named =
      for name <- EmailActions.names(), uniq: true do
        {:ok, handler} = EmailActions.handler(name)
        elem(handler, 0)
      end

    modules = EmailActions.handler_modules()

    assert Enum.sort(modules) == Enum.sort(named)
    assert modules == Enum.uniq(modules)
    assert Enum.reject(modules, &handler?/1) == []
  end

  test "every action requires at least one arg besides its name" do
    assert Enum.reject(
             EmailActions.names(),
             &match?({:ok, [_ | _]}, EmailActions.required_fields(&1))
           ) ==
             []
  end

  test "every per-seat action is a registered action" do
    seats =
      ~w(seat_confirmation seat_cancellation seat_meeting_cancellation seat_reschedule
         seat_reschedule_request seat_reminder seat_email_verification seat_slot_revived)a

    assert Enum.reject(seats, &(EmailActions.seat_action(&1) in EmailActions.names())) == []
  end

  describe "EmailWorker.new/2" do
    test "builds a job for a known action with its required args" do
      assert %{valid?: true} =
               EmailWorker.new(%{"action" => "send_confirmation_emails", "meeting_id" => "m"})
    end

    test "refuses an action no handler knows, so a typo fails the insert" do
      changeset = EmailWorker.new(%{"action" => "send_confirmaton_emails", "meeting_id" => "m"})

      assert {"unknown email action: \"send_confirmaton_emails\"", _opts} =
               changeset.errors[:args]
    end

    test "refuses a job missing a required arg" do
      changeset = EmailWorker.new(%{"action" => "send_reminder_emails", "meeting_id" => "m"})

      assert {"missing required fields: reminder_value, reminder_unit, relevant_until", _opts} =
               changeset.errors[:args]
    end

    test "refuses args without an action" do
      assert {"missing an action", _opts} = EmailWorker.new(%{"meeting_id" => "m"}).errors[:args]
    end

    # Some args are present but nil on purpose (an all-day invitation has no
    # start time); the check is for the key.
    test "accepts a required arg that is present but nil" do
      assert %{valid?: true} =
               EmailWorker.new(%{"action" => "send_confirmation_emails", "meeting_id" => nil})
    end
  end

  defp exported?({module, fun}), do: loaded_export?(module, fun, 1)
  defp exported?({module, fun, :with_job_id}), do: loaded_export?(module, fun, 2)
  defp exported?({module, fun, :with_job}), do: loaded_export?(module, fun, 2)

  defp loaded_export?(module, fun, arity) do
    Code.ensure_loaded?(module) and function_exported?(module, fun, arity)
  end

  # Declaring the behaviour makes the compiler check the callback is there.
  defp handler?(module) do
    Code.ensure_loaded?(module) and
      Handler in List.flatten(Keyword.get_values(module.__info__(:attributes), :behaviour))
  end
end
