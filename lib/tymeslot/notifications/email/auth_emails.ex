defmodule Tymeslot.Notifications.Email.AuthEmails do
  @moduledoc """
  Handles authentication-related email actions: email verification, password reset, an
  admin's invitation, and email change flows.
  """

  require Logger

  alias Tymeslot.Auth.OAuth.Providers
  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Emails.EmailScheduler.LinkArg
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.Notifications.Email.DeliveryOutcome
  alias Tymeslot.Notifications.Email.Handler
  alias Tymeslot.Notifications.Email.JobTime
  alias Tymeslot.Utils.UrlBuilder

  @behaviour Handler

  # A newer request replaced the token, or the user is gone. An unreadable link
  # is recorded.
  @verification_superseded "Verification token superseded by a newer request"
  @reset_superseded "Reset token superseded by a newer request"
  @invitation_superseded "Invitation superseded, accepted or revoked"
  @email_change_superseded "Email change token superseded or revoked"
  @user_gone "User not found"

  @impl Handler
  def expected_discard?(reason),
    do:
      reason in [
        @verification_superseded,
        @reset_superseded,
        @invitation_superseded,
        @email_change_superseded,
        @user_gone
      ]

  @spec handle_email_verification(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_email_verification(%{"user_id" => user_id} = args) do
    with {:ok, verification_url} <- fetch_link(args, "verification_url"),
         {:ok, user} <- fetch_user(user_id, "email verification") do
      if token_superseded?(args, user.verification_token) do
        Logger.info("Skipping superseded email verification job", user_id: user_id)
        {:discard, @verification_superseded}
      else
        deliver_email_verification(user, verification_url)
      end
    end
  end

  defp deliver_email_verification(user, verification_url) do
    case Config.email_service_module().send_email_verification(user, verification_url) do
      {:ok, _result} ->
        Logger.info("Queued email verification sent", user_id: user.id)
        :ok

      {:error, reason} ->
        Logger.error("Failed to send email verification",
          user_id: user.id,
          error: LogFormat.reason(reason)
        )

        DeliveryOutcome.from_error(reason, "Failed to send email verification")
    end
  end

  @spec handle_password_reset(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_password_reset(%{"user_id" => user_id} = args) do
    with {:ok, reset_url} <- fetch_link(args, "reset_url"),
         {:ok, user} <- fetch_user(user_id, "password reset email") do
      if token_superseded?(args, user.reset_token_hash) do
        Logger.info("Skipping superseded password reset job", user_id: user_id)
        {:discard, @reset_superseded}
      else
        deliver_password_reset(user, reset_url)
      end
    end
  end

  defp deliver_password_reset(user, reset_url) do
    case Config.email_service_module().send_password_reset(user, reset_url) do
      {:ok, _result} ->
        Logger.info("Queued password reset email sent", user_id: user.id)
        :ok

      {:error, reason} ->
        Logger.error("Failed to send password reset email",
          user_id: user.id,
          error: LogFormat.reason(reason)
        )

        DeliveryOutcome.from_error(reason, "Failed to send password reset email")
    end
  end

  @spec handle_account_invitation(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_account_invitation(%{"user_id" => user_id} = args) do
    with {:ok, invitation_url} <- fetch_link(args, "invitation_url"),
         {:ok, user} <- fetch_user(user_id, "account invitation email") do
      if token_superseded?(args, user.invitation_token_hash) do
        Logger.info("Skipping superseded account invitation job", user_id: user_id)
        {:discard, @invitation_superseded}
      else
        deliver_account_invitation(user, invitation_url)
      end
    end
  end

  defp deliver_account_invitation(user, invitation_url) do
    case Config.email_service_module().send_account_invitation(user, invitation_url) do
      {:ok, _result} ->
        Logger.info("Queued account invitation email sent", user_id: user.id)
        :ok

      {:error, reason} ->
        Logger.error("Failed to send account invitation email",
          user_id: user.id,
          error: LogFormat.reason(reason)
        )

        DeliveryOutcome.from_error(reason, "Failed to send account invitation email")
    end
  end

  @spec handle_no_password_to_reset(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_no_password_to_reset(%{"user_id" => user_id}) do
    with {:ok, user} <- fetch_user(user_id, "no-password-to-reset notice") do
      result =
        Config.email_service_module().send_no_password_to_reset(
          user,
          sign_in_provider(user),
          UrlBuilder.sign_in_url()
        )

      notice_outcome(result, user, "no-password-to-reset notice")
    end
  end

  # The provider to name: the one the account was created with while it is
  # switched on, else another one linked to it, else none. A password is no way
  # in for these accounts (`Tymeslot.Auth.Authentication` refuses it).
  defp sign_in_provider(user) do
    linked = user |> Providers.linked() |> Enum.map(&Atom.to_string/1)
    if user.provider in linked, do: user.provider, else: List.first(linked)
  end

  @spec handle_signup_attempt_notice(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_signup_attempt_notice(%{"user_id" => user_id}) do
    with {:ok, user} <- fetch_user(user_id, "sign-up attempt notice") do
      result =
        Config.email_service_module().send_signup_attempt_notice(
          user,
          UrlBuilder.sign_in_url(),
          UrlBuilder.password_reset_request_url()
        )

      notice_outcome(result, user, "sign-up attempt notice")
    end
  end

  @spec handle_social_signup_confirmation(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_social_signup_confirmation(%{"email" => email, "provider" => provider} = args) do
    recipient = %{email: email, name: args["name"], locale: args["locale"], id: nil}

    with {:ok, confirm_url} <- fetch_link(args, "confirm_url") do
      case Config.email_service_module().send_social_signup_confirmation(
             recipient,
             provider,
             confirm_url
           ) do
        {:ok, _result} ->
          Logger.info("Queued sign-up confirmation sent")
          :ok

        {:error, reason} ->
          Logger.error("Failed to send sign-up confirmation", error: LogFormat.reason(reason))
          DeliveryOutcome.from_error(reason, "Failed to send sign-up confirmation")
      end
    end
  end

  @spec handle_account_deletion_notice(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_account_deletion_notice(%{"email" => email, "scheduled_at" => scheduled_at} = args) do
    recipient = %{
      email: email,
      name: args["name"],
      locale: args["locale"],
      timezone: args["timezone"],
      id: nil
    }

    restore_url = if args["restorable"] == true, do: UrlBuilder.sign_in_url()

    case DateTime.from_iso8601(scheduled_at) do
      {:ok, at, _offset} -> deliver_account_deletion_notice(recipient, at, restore_url)
      {:error, _reason} -> {:discard, "Unreadable account deletion date"}
    end
  end

  defp deliver_account_deletion_notice(recipient, at, restore_url) do
    case Config.email_service_module().send_account_deletion_notice(recipient, at, restore_url) do
      {:ok, _result} ->
        Logger.info("Queued account deletion notice sent")
        :ok

      {:error, reason} ->
        Logger.error("Failed to send account deletion notice", error: LogFormat.reason(reason))
        DeliveryOutcome.from_error(reason, "Failed to send account deletion notice")
    end
  end

  defp notice_outcome({:ok, _result}, user, label) do
    Logger.info("Queued account notice sent", notice: label, user_id: user.id)
    :ok
  end

  defp notice_outcome({:error, reason}, user, label) do
    Logger.error("Failed to send account notice",
      notice: label,
      user_id: user.id,
      error: LogFormat.reason(reason)
    )

    DeliveryOutcome.from_error(reason, "Failed to send #{label}")
  end

  @spec handle_email_change_verification(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_email_change_verification(%{"user_id" => user_id, "new_email" => new_email} = args) do
    with {:ok, verification_url} <- fetch_link(args, "verification_url"),
         {:ok, user} <- fetch_user(user_id, "email change verification") do
      if token_superseded?(args, user.email_change_token_hash) do
        Logger.info("Skipping superseded email change verification job", user_id: user_id)
        {:discard, @email_change_superseded}
      else
        deliver_email_change_verification(user, new_email, verification_url)
      end
    end
  end

  defp deliver_email_change_verification(user, new_email, verification_url) do
    case Config.email_service_module().send_email_change_verification(
           user,
           new_email,
           verification_url
         ) do
      {:ok, _result} ->
        Logger.info("Queued email change verification sent",
          user_id: user.id,
          new_email: new_email
        )

        :ok

      {:error, reason} ->
        Logger.error("Failed to send email change verification",
          user_id: user.id,
          new_email: new_email,
          error: LogFormat.reason(reason)
        )

        DeliveryOutcome.from_error(reason, "Failed to send email change verification")
    end
  end

  @doc """
  Tells the current address of a requested change. The job is queued with the
  request, so it dates it (`JobTime`).
  """
  @spec handle_email_change_notification(%{String.t() => term()}, Oban.Job.t() | nil) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_email_change_notification(%{"user_id" => user_id, "new_email" => new_email}, job) do
    case UserQueries.get_user_with_profile(user_id) do
      {:ok, user} ->
        case Config.email_service_module().send_email_change_notification(
               user,
               new_email,
               JobTime.queued_at(job)
             ) do
          {:ok, _result} ->
            Logger.info("Queued email change notification sent",
              user_id: user_id,
              new_email: new_email
            )

            :ok

          {:error, reason} ->
            Logger.error("Failed to send email change notification",
              user_id: user_id,
              new_email: new_email,
              error: LogFormat.reason(reason)
            )

            DeliveryOutcome.from_error(reason, "Failed to send email change notification")
        end

      {:error, :not_found} ->
        Logger.warning("User not found for email change notification", user_id: user_id)
        {:discard, @user_gone}
    end
  end

  @doc """
  Confirms an email change to the old and the new address. Each copy is claimed
  on the job, so a retry for the one that failed does not send the other again.
  The job is queued as the change is committed, so it dates it (`JobTime`).
  """
  @spec handle_email_change_confirmations(%{String.t() => term()}, Oban.Job.t() | nil) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_email_change_confirmations(
        %{"user_id" => user_id, "old_email" => old_email, "new_email" => new_email},
        job
      ) do
    with {:ok, user} <- fetch_user(user_id, "email change confirmations") do
      job_id = job && job.id
      changed_at = JobTime.queued_at(job)

      [old_result, new_result] =
        results =
        for role <- [:old, :new] do
          DeliveryClaims.once(job_id, "email_change_confirmation:#{role}", fn ->
            Config.email_service_module().send_email_change_confirmation(
              role,
              user,
              old_email,
              new_email,
              changed_at
            )
          end)
        end

      Logger.info("Email change confirmations sent",
        user_id: user_id,
        old_sent: DeliveryOutcome.succeeded?(old_result),
        new_sent: DeliveryOutcome.succeeded?(new_result)
      )

      DeliveryOutcome.from_results("email change confirmation", [user_id: user_id], results)
    end
  end

  # A link that cannot be read back (tampered, or encrypted under a key since
  # rotated away) can never become readable on a retry, so the job is dropped.
  defp fetch_link(args, key) do
    case LinkArg.fetch(args, key) do
      {:ok, url} ->
        {:ok, url}

      :error ->
        Logger.error("Email job carries no readable link",
          action: args["action"],
          user_id: args["user_id"]
        )

        {:discard, "Link missing or unreadable"}
    end
  end

  defp fetch_user(user_id, label) do
    case UserQueries.get_user_with_profile(user_id) do
      {:ok, user} ->
        {:ok, user}

      {:error, :not_found} ->
        Logger.warning("User not found for auth email", email: label, user_id: user_id)
        {:discard, @user_gone}
    end
  end

  # A job's token has been superseded when the hash it was enqueued with no
  # longer matches the hash currently stored for the user — i.e. a later request
  # rotated the token after this job was queued, or a credential change
  # revoked it (the stored hash is then nil). Jobs enqueued before token
  # hashes were tracked carry no "token_hash" and are always delivered.
  defp token_superseded?(args, current_hash) do
    case Map.get(args, "token_hash") do
      nil -> false
      job_hash -> job_hash != current_hash
    end
  end
end
