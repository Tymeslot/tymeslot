defmodule Tymeslot.Notifications.Email.IntegrationEmails do
  @moduledoc """
  Handles integration- and calendar-related email actions: integration health notifications,
  calendar invitations, and event update notifications.
  """

  require Logger

  alias Tymeslot.Auth
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.CalendarGrid
  alias Tymeslot.CalendarGrid.UndeliveredUpdates
  alias Tymeslot.Emails.BookingDelivery
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries
  alias Tymeslot.Integrations.Shared.IntegrationTypes
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Integrations.Video.RoomCreationError
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.Meetings.AttendeeNotifications.ExchangeNotes
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity
  alias Tymeslot.Notifications.Email.CalendarEventDetails
  alias Tymeslot.Notifications.Email.DeliveryOutcome
  alias Tymeslot.Notifications.Email.Handler

  @behaviour Handler

  # The user, integration or event is gone, or the condition the email was
  # about has cleared. Unknown error codes and unreadable dates are recorded.
  @gone "User or integration not found"
  @reauth_resolved "Integration no longer needs reauth"
  @reminder_moot "Reauth reminder no longer applies"
  @deletion_pending "Account pending deletion"
  @room_error_cleared "Room creation error no longer recorded"
  @user_gone "User not found"
  @event_gone "Event or user not found"
  @no_timing "Cached event has no timing"
  @calendar_no_longer_closing "Calendar can be read again or no longer blocks times"

  @impl Handler
  def expected_discard?(reason),
    do:
      reason in [
        @gone,
        @reauth_resolved,
        @reminder_moot,
        @deletion_pending,
        @room_error_cleared,
        @user_gone,
        @event_gone,
        @no_timing,
        @calendar_no_longer_closing
      ]

  @spec handle_integration_unhealthy_notification(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_integration_unhealthy_notification(%{
        "user_id" => user_id,
        "integration_id" => integration_id,
        "integration_type" => integration_type
      }) do
    with_user_and_integration(
      {user_id, integration_type, integration_id},
      "unhealthy notification",
      fn
        user, integration, kind ->
          case Config.email_service_module().send_integration_unhealthy_notification(
                 user,
                 integration,
                 kind
               ) do
            {:ok, _result} ->
              Logger.info("Integration unhealthy notification sent",
                user_id: user_id,
                integration_id: integration_id,
                type: kind
              )

              IntegrationHealthStateQueries.update_fields(
                kind,
                integration_id,
                notification_sent_at: DateTime.utc_now()
              )

              :ok

            {:error, reason} ->
              Logger.error("Failed to send integration unhealthy notification",
                user_id: user_id,
                integration_id: integration_id,
                error: LogFormat.reason(reason)
              )

              DeliveryOutcome.from_error(reason, "Failed to send notification")
          end
      end
    )
  end

  @spec handle_integration_reauth_notification(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_integration_reauth_notification(%{
        "user_id" => user_id,
        "integration_id" => integration_id,
        "integration_type" => integration_type
      }) do
    with_user_and_integration(
      {user_id, integration_type, integration_id},
      "reauth notification",
      &send_reauth_notification(&1, &2, &3, :notification),
      :as_stored
    )
  end

  @spec handle_integration_reauth_reminder(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_integration_reauth_reminder(%{
        "user_id" => user_id,
        "integration_id" => integration_id,
        "integration_type" => integration_type,
        "flagged_at" => flagged_at
      }) do
    with_user_and_integration(
      {user_id, integration_type, integration_id},
      "reauth reminder",
      fn user, integration, kind ->
        if awaiting_reconnection_since?(integration, flagged_at) do
          send_reauth_notification(user, integration, kind, :reminder)
        else
          {:discard, @reminder_moot}
        end
      end,
      :as_stored
    )
  end

  # Not reconnected since the flag the reminder is about, and not switched off
  # by its owner, who then has no use for it.
  defp awaiting_reconnection_since?(
         %{needs_reauth: true, is_active: true, reauth_flagged_at: %DateTime{} = at},
         flagged_at
       ),
       do: DateTime.to_iso8601(at) == flagged_at

  defp awaiting_reconnection_since?(_integration, _flagged_at), do: false

  # The integration is re-read at send time rather than trusted from the job
  # args, so a user who reconnected between the flag and the send is not told
  # to reconnect something that already works.
  defp send_reauth_notification(_user, %{needs_reauth: false} = integration, kind, _notice) do
    Logger.info("Integration no longer needs reauth, discarding notification",
      integration_id: integration.id,
      type: kind
    )

    {:discard, @reauth_resolved}
  end

  # A refusal while the account waits to be deleted is often the owner
  # revoking access on their way out, and every path that flags (a sync, a
  # webhook, the token refresh) ends here. A restore lands on the fix instead
  # (`AccountRestoreController`), so nothing is lost by staying quiet.
  defp send_reauth_notification(
         %{deletion_scheduled_at: %DateTime{}} = user,
         integration,
         type,
         _notice
       ) do
    Logger.info("Account pending deletion, discarding reauth notification",
      user_id: user.id,
      integration_id: integration.id,
      type: type
    )

    {:discard, @deletion_pending}
  end

  defp send_reauth_notification(user, integration, kind, notice) do
    case deliver_reauth_notice(notice, user, integration, kind) do
      {:ok, _result} ->
        Logger.info("Integration reauth notification sent",
          notice: notice,
          user_id: user.id,
          integration_id: integration.id,
          type: kind
        )

        :ok

      {:error, reason} ->
        Logger.error("Failed to send integration reauth notification",
          notice: notice,
          user_id: user.id,
          integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        DeliveryOutcome.from_error(reason, "Failed to send notification")
    end
  end

  defp deliver_reauth_notice(:notification, user, integration, kind),
    do:
      Config.email_service_module().send_integration_reauth_notification(user, integration, kind)

  defp deliver_reauth_notice(:reminder, user, integration, kind),
    do: Config.email_service_module().send_integration_reauth_reminder(user, integration, kind)

  @spec handle_integration_paused_notification(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_integration_paused_notification(%{
        "user_id" => user_id,
        "integration_id" => integration_id,
        "integration_type" => integration_type,
        "cutoff_days" => days_unhealthy
      }) do
    with_user_and_integration(
      {user_id, integration_type, integration_id},
      "paused notification",
      fn
        user, integration, kind ->
          case Config.email_service_module().send_integration_paused_notification(
                 user,
                 integration,
                 kind,
                 days_unhealthy
               ) do
            {:ok, _result} ->
              Logger.info("Integration paused notification sent",
                user_id: user_id,
                integration_id: integration_id,
                type: kind
              )

              :ok

            {:error, reason} ->
              Logger.error("Failed to send integration paused notification",
                user_id: user_id,
                integration_id: integration_id,
                error: LogFormat.reason(reason)
              )

              DeliveryOutcome.from_error(reason, "Failed to send notification")
          end
      end
    )
  end

  @spec handle_video_room_creation_error_notification(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_video_room_creation_error_notification(%{
        "user_id" => user_id,
        "integration_id" => integration_id,
        "error_code" => error_code
      }) do
    case RoomCreationError.parse(error_code) do
      {:ok, code} ->
        with_user_and_integration(
          {user_id, :video, integration_id},
          "room creation error notification",
          fn user, integration, _kind ->
            with :ok <- still_worth_sending(integration, code),
                 do: deliver_room_creation_error_notification(user, integration, code)
          end
        )

      :error ->
        Logger.warning("Unknown video room creation error code, discarding notification",
          integration_id: integration_id,
          code: error_code
        )

        {:discard, "Unknown room creation error code"}
    end
  end

  # The integration is re-read at send time, so an owner whose server was fixed
  # (and whose next booking got its room) between the refusal and the send is
  # not told about something that already works, and an integration switched
  # off or disconnected meanwhile is not told about bookings it no longer
  # takes. Each of these gives the claim on the email back, so the one notice
  # the owner gets is not spent on an email nobody receives.
  defp still_worth_sending(%{room_creation_error: code, is_active: true, deleted_at: nil}, code),
    do: :ok

  defp still_worth_sending(integration, code) do
    RoomCreationError.release(integration.id, code)

    Logger.info("Video room creation refusal no longer worth an email, discarding notification",
      integration_id: integration.id,
      code: code
    )

    {:discard, @room_error_cleared}
  end

  defp deliver_room_creation_error_notification(user, integration, code) do
    case Config.email_service_module().send_video_room_creation_error_notification(
           user,
           integration
         ) do
      {:ok, _result} ->
        Logger.info("Video room creation error notification sent",
          user_id: user.id,
          integration_id: integration.id
        )

        :ok

      {:error, reason} ->
        Logger.error("Failed to send video room creation error notification",
          user_id: user.id,
          integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        delivery_failure(reason, integration, code)
    end
  end

  # A rejected recipient is the one failure no retry mends, so the claim goes
  # back: the owner was never told, and the next refusal may reach an address
  # that works. Anything else is retried with the claim still held, since the
  # email may yet go out.
  defp delivery_failure({:recipient_rejected, _reason} = rejection, integration, code) do
    RoomCreationError.release(integration.id, code)
    DeliveryOutcome.from_error(rejection, "Failed to send notification")
  end

  defp delivery_failure(reason, _integration, _code),
    do: DeliveryOutcome.from_error(reason, "Failed to send notification")

  @spec handle_calendars_removed_notification(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_calendars_removed_notification(%{
        "user_id" => user_id,
        "integration_id" => integration_id,
        "calendar_names" => [_first | _rest] = calendar_names
      }) do
    with_user_and_integration(
      {user_id, :calendar, integration_id},
      "calendars removed notification",
      fn
        user, integration, _kind ->
          case Config.email_service_module().send_calendars_removed_notification(
                 user,
                 integration,
                 calendar_names
               ) do
            {:ok, _result} ->
              Logger.info("Calendars removed notification sent",
                user_id: user_id,
                integration_id: integration_id
              )

              :ok

            {:error, reason} ->
              Logger.error("Failed to send calendars removed notification",
                user_id: user_id,
                integration_id: integration_id,
                error: LogFormat.reason(reason)
              )

              DeliveryOutcome.from_error(reason, "Failed to send notification")
          end
      end
    )
  end

  # The refusal is checked again as the email goes out: a sync since may have
  # read the calendar, or its owner stopped it blocking.
  @spec handle_calendar_unreadable_notification(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_calendar_unreadable_notification(%{
        "user_id" => user_id,
        "integration_id" => integration_id,
        "calendar_id" => calendar_id
      }) do
    with_user_and_integration(
      {user_id, :calendar, integration_id},
      "unreadable calendar notification",
      fn user, integration, _kind ->
        if ReadRefusal.closes_page?(integration, calendar_id),
          do: send_calendar_unreadable(user, integration, calendar_id),
          else: {:discard, @calendar_no_longer_closing}
      end
    )
  end

  defp send_calendar_unreadable(user, integration, calendar_id) do
    calendar = %{
      name: ReadRefusal.calendar_name(integration, calendar_id),
      takes_bookings?: Blocking.booking_calendar?(integration, calendar_id)
    }

    case Config.email_service_module().send_calendar_unreadable_notification(
           user,
           integration,
           calendar
         ) do
      {:ok, _result} ->
        ReadRefusal.told(integration, calendar_id)

      {:error, reason} ->
        Logger.error("Failed to send unreadable calendar notification",
          user_id: user.id,
          integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        # No later email would reach the address either.
        if match?({:recipient_rejected, _rejection}, reason),
          do: ReadRefusal.told(integration, calendar_id)

        DeliveryOutcome.from_error(reason, "Failed to send notification")
    end
  end

  @doc "Delivers a trusted calendar invitation snapshot only while its organizer remains active."
  @spec handle_calendar_invitation(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_calendar_invitation(%{"user_id" => user_id} = args) do
    with {:ok, user} <- Auth.get_user_with_profile(user_id),
         {:ok, details} <- CalendarEventDetails.invitation_details(user, with_notes(args)),
         {:ok, _email_result} <-
           Config.email_service_module().send_calendar_invitation(
             args["attendee_email"],
             held_entries(details, args["attendee_email"])
           ) do
      Logger.info("Calendar invitation sent",
        attendee_email: args["attendee_email"],
        event_uid: args["event_uid"]
      )

      :ok
    else
      {:error, :not_found} ->
        Logger.warning("User not found for calendar invitation", user_id: user_id)
        {:discard, @user_gone}

      {:error, :owner_not_found} ->
        {:discard, @user_gone}

      {:error, "Invalid datetime: " <> _rest = reason} ->
        Logger.warning("Invalid datetime in calendar invitation args", reason: reason)
        {:discard, reason}

      {:error, reason} ->
        Logger.log(DeliveryOutcome.log_level(reason), "Failed to send calendar invitation",
          attendee_email: args["attendee_email"],
          error: LogFormat.reason(reason)
        )

        reason
        |> DeliveryOutcome.from_error("Failed to send calendar invitation")
        |> DeliveryOutcome.slow_retries_in_doubt([{:error, reason}])
    end
  end

  defp with_notes(%{"event_notes" => source, "user_id" => user_id} = args),
    do: Map.put(args, "event_description", ExchangeNotes.read(source, user_id))

  defp with_notes(args), do: args

  # One job carries the whole recipient list, so each recipient is claimed
  # separately (`DeliveryClaims`): a job the Oban lifeline rescues part-way
  # through re-mails nobody it already reached.
  @doc "Delivers calendar updates with one sender snapshot and durable per-recipient claims."
  @spec handle_event_update_notification(%{String.t() => term()}, DeliveryClaims.job_id()) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_event_update_notification(
        %{"event_uid" => event_uid, "integration_id" => integration_id} = args,
        job_id
      ) do
    with {:ok, user} <- Auth.get_user_with_profile(args["user_id"]),
         {:ok, current_event} <- updated_event(args, integration_id, event_uid),
         changes = CalendarEventDetails.changes(current_event, args),
         false <- nothing_to_announce?(changes, args),
         {:ok, details} <-
           CalendarEventDetails.update_details(user, current_event, changes, args),
         {:ok, details, _sender} <- prepare_sender(details) do
      deliver_event_update(
        args["attendee_emails"],
        details,
        {integration_id, event_uid},
        job_id
      )
    else
      not_sent -> event_update_not_sent(not_sent, event_uid)
    end
  end

  # Why an update notification went to nobody: `true` when nothing changed
  # that a guest would see, otherwise the error of the step that stopped it.
  defp event_update_not_sent({:error, :not_found}, event_uid) do
    Logger.warning("Event or user not found for update notification", event_uid: event_uid)
    {:discard, @event_gone}
  end

  defp event_update_not_sent({:error, {:sender, :owner_not_found}}, _event_uid),
    do: {:discard, @user_gone}

  defp event_update_not_sent({:error, :no_timing}, event_uid) do
    Logger.warning("Cached event has no start or end, cannot describe the update",
      event_uid: event_uid
    )

    {:discard, @no_timing}
  end

  defp event_update_not_sent(true, event_uid) do
    Logger.info("No effective changes detected, skipping notification", event_uid: event_uid)
    :ok
  end

  defp event_update_not_sent({:error, {:sender, reason}}, _event_uid),
    do: DeliveryOutcome.from_error(reason, "Failed to prepare event update sender")

  # Marks a sender resolution failure apart from the steps before it, which
  # describe the update, so each is reported as what it is.
  defp prepare_sender(details) do
    with {:error, reason} <- BookingDelivery.prepare(details), do: {:error, {:sender, reason}}
  end

  # A job that carries the event as the update left it describes that: it was
  # sent for a write that drops the event's cached row, one to a whole series
  # or a move to another calendar.
  defp updated_event(%{"event" => %{} = snapshot}, _integration_id, _event_uid),
    do: CalendarEventDetails.snapshot_event(snapshot)

  defp updated_event(args, integration_id, event_uid) do
    with {:ok, event} <- CalendarGrid.get_cached_event_with_video(integration_id, event_uid),
         do: {:ok, ExchangeNotes.put(event, args["event_description"])}
  end

  # An empty diff against a recorded baseline is a genuine no-op (an Oban
  # retry of a change already applied lands here) and stays `:ok`. A first
  # notification has no baseline to diff, so an empty list there would mean
  # "nothing to compare against", never "nothing changed"; it is never
  # skipped. `CalendarEventDetails.changes/2` always lists the time for one
  # in any case.
  defp nothing_to_announce?([], args), do: not CalendarEventDetails.first_notification?(args)
  defp nothing_to_announce?(_changes, _args), do: false

  # A guest the email fails for is recorded on the event for the organiser
  # (`UndeliveredUpdates`), and a guest it reaches cleared, so a retry that gets
  # through takes the notice down again. A failure retries the job, snoozes it
  # past an open circuit or for a guest whose address may be dead, or discards
  # it when every remaining address is rejected outright; the guests already
  # reached are not re-mailed, as each holds its claim.
  defp deliver_event_update(attendee_emails, details, {integration_id, event_uid}, job_id) do
    results =
      Enum.map(attendee_emails, fn email ->
        result =
          DeliveryClaims.once(job_id, "attendee:#{email}", fn ->
            Config.email_service_module().send_event_update_notification(
              email,
              held_entries(details, email)
            )
          end)

        UndeliveredUpdates.note_delivery(integration_id, event_uid, email, result)
        result
      end)

    metadata = [event_uid: event_uid, attendee_count: length(attendee_emails)]

    outcome =
      "event update"
      |> DeliveryOutcome.from_results(metadata, results)
      |> DeliveryOutcome.slow_retries_in_doubt(results)

    with :ok <- outcome do
      Logger.info("Event update notifications sent", metadata)
    end
  end

  # `details` with the further entries the guest at `email` holds alone.
  defp held_entries(details, email),
    do: Map.update!(details, :other_entries, &SeriesIdentity.held_by(&1, email))

  # The owner and the integration a notice is about, both re-read at send
  # time; either one gone discards the job, as there is nobody left to tell.
  # A notice's kind arrives as a job-arg string and is parsed here, once; one
  # this build does not know names no integration it can find, so it is gone
  # too.
  #
  # `read` says what becomes of a row whose credentials no longer decrypt.
  # `:decrypted` (the default) flags it for reauthentication and discards the
  # notice. `:as_stored` hands it over as stored, for a notice that reads no
  # credential: the reconnect notice is the one that row needs, and treating it
  # as gone would leave its owner, already flagged, never told.
  defp with_user_and_integration(
         {user_id, integration_type, integration_id},
         label,
         fun,
         read \\ :decrypted
       ) do
    with {:ok, kind} <- parse_kind(integration_type),
         {:ok, user} <- UserQueries.get_user(user_id),
         {:ok, integration} <- fetch_integration(kind, integration_id, read) do
      fun.(user, integration, kind)
    else
      {:error, :not_found} ->
        Logger.warning("User or integration not found for an integration notice",
          notice: label,
          user_id: user_id,
          integration_id: integration_id
        )

        {:discard, @gone}
    end
  end

  defp parse_kind(integration_type) do
    case IntegrationTypes.parse(integration_type) do
      {:ok, _kind} = ok -> ok
      :error -> {:error, :not_found}
    end
  end

  defp fetch_integration(kind, integration_id, read) do
    case IntegrationTypes.queries(kind).get(integration_id) do
      {:ok, _integration} = ok ->
        ok

      {:error, :not_found} = not_found ->
        not_found

      {:error, :requires_reencryption, stored} when read == :as_stored ->
        {:ok, stored}

      {:error, :requires_reencryption, integration} ->
        ReauthHandling.flag(kind, integration)
        {:error, :not_found}
    end
  end
end
