defmodule Tymeslot.Workers.SendConnectAccountRestricted do
  @moduledoc """
  Sends the host email notifying them that Stripe has flagged their connected
  account as restricted.

  Enqueued from `Tymeslot.MeetingPayments.ConnectAccounts.apply_account_event/2`
  only on a transition into a different `disabled_reason`, in the transaction
  that records it.

  Loads the row inside `perform/1` so the email reflects the committed
  account state, even if a follow-up event has already updated the row. An
  account whose restriction has been lifted by then gets no email.

  The send is claimed through `Tymeslot.Jobs.DeliveryClaims`, so a job the
  Oban lifeline rescues after the email went out does not send it again.
  """

  use Oban.Worker,
    queue: :emails,
    max_attempts: 5,
    priority: 0,
    unique: [
      keys: [:connect_account_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended],
      period: 86_400
    ]

  require Logger

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Emails.Templates.ConnectAccountRestricted
  alias Tymeslot.Emails.Templates.ConnectAccountRestricted.RestrictionContext
  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.MeetingPayments
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.Notifications.Telemetry
  alias Tymeslot.Profiles
  alias Tymeslot.Workers.TransactionalEmailDelivery

  @behaviour ExpectedJobOutcome

  # The account or its user is gone, the restriction was lifted, or the
  # recipient already raised its own alert; missing ids and a user without an
  # email address are recorded.
  @account_gone "connect_account not found"
  @user_gone "user not found"
  @restriction_lifted "restriction lifted"

  @impl ExpectedJobOutcome
  def expected_outcome?(reason),
    do:
      reason in [@account_gone, @user_gone, @restriction_lifted] or
        TransactionalEmailDelivery.recipient_rejected?(reason)

  @impl Oban.Worker
  def perform(%Oban.Job{} = job),
    do: Telemetry.track_email_job(job, "send_connect_account_restricted", fn -> run(job) end)

  defp run(%Oban.Job{args: %{"connect_account_id" => id} = args} = job) do
    case MeetingPayments.get_connect_account(id) do
      nil ->
        Logger.warning("Connect-restricted email skipped — connect_account not found",
          connect_account_id: id
        )

        {:discard, @account_gone}

      %ConnectAccountSchema{user_id: nil} ->
        Logger.warning("Connect-restricted email skipped — connect_account has no user_id",
          connect_account_id: id
        )

        {:discard, "missing user_id"}

      %ConnectAccountSchema{disabled_reason: nil} ->
        Logger.info("Connect-restricted email not sent, the restriction was lifted",
          connect_account_id: id
        )

        {:discard, @restriction_lifted}

      %ConnectAccountSchema{} = account ->
        send_email(account, args, job)
    end
  end

  defp run(%Oban.Job{args: args}) do
    Logger.error("SendConnectAccountRestricted missing connect_account_id",
      args: LogFormat.reason(args)
    )

    {:discard, "missing connect_account_id"}
  end

  defp send_email(account, args, job) do
    case UserQueries.get_user_with_profile(account.user_id) do
      {:ok, %UserSchema{email: email} = user} when is_binary(email) and email != "" ->
        DeliveryClaims.once(job, "restricted_email", fn -> deliver(account, user, args, job) end)

      {:ok, _user} ->
        Logger.warning("Connect-restricted email skipped — user has no email",
          user_id: account.user_id
        )

        {:discard, "user has no email"}

      {:error, :not_found} ->
        Logger.warning("Connect-restricted email skipped — user not found",
          user_id: account.user_id
        )

        {:discard, @user_gone}
    end
  end

  defp deliver(account, user, args, job) do
    context = build_context(account, user, args)

    context
    |> ConnectAccountRestricted.render()
    |> TransactionalEmailDelivery.deliver(job, "Connect-restricted email delivery failed",
      connect_account_id: account.id
    )
  end

  defp build_context(account, user, args) do
    %RestrictionContext{
      host_email: user.email,
      host_name: Profiles.user_display_name(user),
      host_user_id: user.id,
      disabled_reason: account.disabled_reason,
      previous_disabled_reason: args["previous_disabled_reason"],
      charges_enabled: account.charges_enabled,
      payouts_enabled: account.payouts_enabled,
      dashboard_url: args["dashboard_url"]
    }
  end
end
