defmodule Tymeslot.Notifications.Email.EmailSendingEmails do
  @moduledoc """
  Email actions telling an account owner about their custom email sender:
  that it is failing, and that it was changed. Both go to the account's own
  address through the platform mailer.

  The decision to send is made where the job is inserted (the failure
  transition in `Tymeslot.EmailSending.DeliveryStatus`, a committed change in
  `Tymeslot.EmailSending`), so these handlers only look up the owner and send.
  """

  require Logger

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Notifications.Email.DeliveryOutcome

  @user_gone "User not found"

  @doc """
  Whether `reason`, from a discard this module returned, is an expected end
  of the email job rather than a fault
  (see `Tymeslot.Infrastructure.ExpectedJobOutcome`).
  """
  @spec expected_discard?(term()) :: boolean()
  def expected_discard?(reason), do: reason == @user_gone

  @spec handle_custom_sender_failing(%{String.t() => term()}) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_custom_sender_failing(%{"user_id" => user_id, "category" => category}) do
    with {:ok, user} <- fetch_user(user_id) do
      user
      |> Config.email_service_module().send_custom_sender_failing(category)
      |> outcome(user, "custom sender failing notice")
    end
  end

  @doc """
  Sends the changed notice. The job was inserted in the transaction that made
  the change, so its `inserted_at` is when the change happened, whatever
  retries delayed the send; without a persisted job, now stands in.
  """
  @spec handle_custom_sender_changed(%{String.t() => term()}, Oban.Job.t() | nil) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def handle_custom_sender_changed(%{"user_id" => user_id, "change" => change}, job) do
    with {:ok, user} <- fetch_user(user_id) do
      user
      |> Config.email_service_module().send_custom_sender_changed(change, changed_at(job))
      |> outcome(user, "custom sender changed notice")
    end
  end

  defp changed_at(%Oban.Job{inserted_at: %DateTime{} = inserted_at}), do: inserted_at
  defp changed_at(_unsaved_job), do: Clock.utc_now()

  defp fetch_user(user_id) do
    case UserQueries.get_user_with_profile(user_id) do
      {:ok, user} -> {:ok, user}
      {:error, :not_found} -> {:discard, @user_gone}
    end
  end

  defp outcome({:ok, _result}, user, label) do
    Logger.info("Queued account notice sent", notice: label, user_id: user.id)
    :ok
  end

  defp outcome({:error, reason}, user, label) do
    Logger.error("Failed to send account notice",
      notice: label,
      user_id: user.id,
      error: LogFormat.reason(reason)
    )

    DeliveryOutcome.from_error(reason, "Failed to send #{label}")
  end
end
