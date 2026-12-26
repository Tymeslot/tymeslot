defmodule Tymeslot.Emails.EmailServiceBehaviour do
  @moduledoc """
  Behavior for email service operations.
  """

  @type appointment_details :: Tymeslot.Emails.EmailService.appointment_details()
  @type user_map :: Tymeslot.Emails.EmailService.user_map()

  @callback send_appointment_confirmation_to_organizer(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_booking_request_received(struct()) :: {:ok, any()} | {:error, any()}
  @callback send_booking_request_received(struct(), keyword()) :: {:ok, any()} | {:error, any()}
  @callback send_booking_email_verification(struct(), String.t()) ::
              {:ok, any()} | {:error, any()}

  @callback send_seat_email_verification(struct(), struct(), String.t()) ::
              {:ok, any()} | {:error, any()}

  @callback send_booking_approval_request(atom(), struct(), map(), String.t(), keyword()) ::
              {:ok, any()} | {:error, any()}
  @callback send_booking_approval_request(atom(), struct(), map(), String.t()) ::
              {:ok, any()} | {:error, any()}

  @callback send_booking_request_outcome(atom(), struct()) :: {:ok, any()} | {:error, any()}
  @callback send_reschedule_request_expired(struct(), String.t()) ::
              {:ok, any()} | {:error, any()}

  @callback send_appointment_confirmation_to_attendee(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_guest_confirmation(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_seat_reschedule_to_participant(String.t(), appointment_details(), map()) ::
              {:ok, any()} | {:error, any()}
  @callback send_seat_update_to_organizer(
              :booked | :revived | :cancelled | :moved,
              String.t(),
              appointment_details()
            ) ::
              {:ok, any()} | {:error, any()}
  @callback send_series_confirmation(:attendee | :organizer, String.t(), map()) ::
              {:ok, any()} | {:error, any()}
  @callback send_series_cancellation(:attendee | :organizer, String.t(), map()) ::
              {:ok, any()} | {:error, any()}
  @callback send_series_request(:attendee | :organizer, String.t(), map()) ::
              {:ok, any()} | {:error, any()}
  @callback send_series_request_outcome(:declined | :expired, String.t(), map()) ::
              {:ok, any()} | {:error, any()}
  @callback send_registration_closed(
              String.t(),
              appointment_details(),
              [Tymeslot.Emails.Templates.RegistrationClosed.entry()]
            ) ::
              {:ok, any()} | {:error, any()}
  @callback send_guest_reschedule(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_guest_cancellation(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_reschedule_email_to_organizer(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_reschedule_email_to_attendee(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_video_link_to_attendee(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_guest_video_link(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_end_change_to_attendee(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_guest_end_change(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_end_change_to_organizer(map(), String.t(), map()) ::
              {:ok, any()} | {:error, any()}
  @callback send_appointment_reminder_to_organizer(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_guest_reminder(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_appointment_reminder_to_attendee(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_cancellation_email_to_attendee(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_cancellation_email_to_organizer(String.t(), appointment_details()) ::
              {:ok, any()} | {:error, any()}
  @callback send_calendar_sync_error(map(), any()) :: {:ok, any()} | {:error, any()}
  @callback send_calendar_change_error(map(), :update | :delete | :replaced, any()) ::
              {:ok, any()} | {:error, any()}

  @callback send_email_verification(user_map(), String.t()) :: {:ok, any()} | {:error, any()}
  @callback send_password_reset(user_map(), String.t()) :: {:ok, any()} | {:error, any()}
  @callback send_account_invitation(user_map(), String.t()) :: {:ok, any()} | {:error, any()}
  @callback send_no_password_to_reset(user_map(), String.t() | nil, String.t()) ::
              {:ok, any()} | {:error, any()}
  @callback send_signup_attempt_notice(user_map(), String.t(), String.t()) ::
              {:ok, any()} | {:error, any()}
  @callback send_account_deletion_notice(user_map(), DateTime.t(), String.t() | nil) ::
              {:ok, any()} | {:error, any()}
  @callback send_social_signup_confirmation(user_map(), String.t(), String.t()) ::
              {:ok, any()} | {:error, any()}
  @callback send_booking_link(user_map(), String.t()) :: {:ok, any()} | {:error, any()}
  @callback send_email_change_verification(user_map(), String.t(), String.t()) ::
              {:ok, any()} | {:error, any()}
  @callback send_email_change_notification(user_map(), String.t(), DateTime.t()) ::
              {:ok, any()} | {:error, any()}
  @callback send_custom_sender_failing(user_map(), String.t()) :: {:ok, any()} | {:error, any()}
  @callback send_bookings_refused_by_sending_limit(user_map()) :: {:ok, any()} | {:error, any()}
  @callback send_custom_sender_changed(user_map(), String.t(), DateTime.t()) ::
              {:ok, any()} | {:error, any()}
  @callback send_email_change_confirmation(
              :old | :new,
              user_map(),
              String.t(),
              String.t(),
              DateTime.t()
            ) :: {:ok, any()} | {:error, any()}
  @callback send_reschedule_request(map()) :: {:ok, any()} | {:error, any()}
  @callback send_reschedule_request_unanswered(map(), String.t()) ::
              {:ok, any()} | {:error, any()}
  @callback send_reschedule_request_lapsed(map()) :: {:ok, any()} | {:error, any()}
  @callback send_integration_unhealthy_notification(
              user_map(),
              %{required(:provider) => atom(), optional(atom()) => term()},
              atom() | String.t()
            ) ::
              {:ok, any()} | {:error, any()}
  @callback send_integration_reauth_notification(
              user_map(),
              %{required(:provider) => atom(), optional(atom()) => term()},
              atom() | String.t()
            ) ::
              {:ok, any()} | {:error, any()}
  @callback send_integration_reauth_reminder(
              user_map(),
              %{required(:provider) => atom(), optional(atom()) => term()},
              atom() | String.t()
            ) ::
              {:ok, any()} | {:error, any()}
  @callback send_integration_paused_notification(
              user_map(),
              %{required(:provider) => atom(), optional(atom()) => term()},
              atom() | String.t(),
              pos_integer()
            ) ::
              {:ok, any()} | {:error, any()}
  @callback send_channel_switched_off(
              user_map(),
              channel :: :webhook | :slack | :telegram,
              name :: String.t(),
              reason :: atom()
            ) :: {:ok, any()} | {:error, any()}
  @callback send_video_room_creation_error_notification(user_map(), map()) ::
              {:ok, any()} | {:error, any()}
  @callback send_video_room_out_of_reach(user_map(), String.t(), [map()]) ::
              {:ok, any()} | {:error, any()}
  @callback send_calendars_removed_notification(user_map(), map(), [String.t()]) ::
              {:ok, any()} | {:error, any()}
  @callback send_calendar_unreadable_notification(
              user_map(),
              map(),
              Tymeslot.Emails.EmailService.unreadable_calendar()
            ) ::
              {:ok, any()} | {:error, any()}
  @callback send_external_booking_change(map(), String.t(), :deleted | :modified) ::
              {:ok, any()} | {:error, any()}
  @callback send_calendar_invitation(String.t(), map()) :: {:ok, any()} | {:error, any()}
  @callback send_event_update_notification(String.t(), map()) :: {:ok, any()} | {:error, any()}
  @callback send_admin_alert(
              recipient :: String.t(),
              category :: String.t(),
              severity :: :info | :warning | :error,
              message :: String.t(),
              metadata :: map()
            ) :: {:ok, any()} | {:error, any()}
  @callback send_admin_alert_digest(recipient :: String.t(), digest :: map()) ::
              {:ok, any()} | {:error, any()}
end
