defmodule Tymeslot.Emails.EmailScheduler.AccountScheduler do
  @moduledoc "Schedules account management emails via Oban."

  alias Tymeslot.Emails.EmailScheduler.{Helpers, LinkArg}
  alias Tymeslot.Emails.Templates.CustomSenderChanged
  alias Tymeslot.EmailSending.DeliveryStatus
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  @activation_window_seconds 60

  @doc """
  Schedules email change verification and notification emails.

  Enqueues two jobs, in one transaction: one to send a verification email to
  the new address, and one to notify the current address of the pending
  change. Both use a 10-minute uniqueness window to prevent duplicate sends.
  A failure enqueues neither and is returned.

  The verification link is stored encrypted (see `LinkArg`). The job carries
  the token's hash instead, both as its uniqueness key (each request mints a
  new token, so each gets its own email) and so the worker can discard it once
  the token has been replaced or revoked.
  """
  @spec schedule_email_change_emails(term(), String.t(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def schedule_email_change_emails(user_id, new_email, verification_url, token_hash) do
    verification =
      %{
        "action" => "send_email_change_verification",
        "user_id" => user_id,
        "new_email" => new_email,
        "token_hash" => token_hash
      }
      |> LinkArg.put("verification_url", verification_url)
      |> EmailWorker.new(
        unique: [
          period: 600,
          fields: [:args, :queue],
          keys: [:action, :user_id, :new_email, :token_hash]
        ]
      )

    # Both or neither: a verification link sent without the notice to the
    # current address would let a change slip past its owner.
    transaction =
      Repo.transaction(fn ->
        with {:ok, _scheduled} <- Helpers.insert(verification, user_id: user_id),
             {:ok, _scheduled} <- insert_email_change_notification(user_id, new_email) do
          :ok
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, :ok} <- transaction, do: :ok
  end

  @doc """
  Schedules only the notice to the current address of a pending email change,
  for a change whose verification link is never sent. Same uniqueness window
  as `schedule_email_change_emails/4`.
  """
  @spec schedule_email_change_notification(term(), String.t()) :: :ok | {:error, term()}
  def schedule_email_change_notification(user_id, new_email) do
    user_id
    |> insert_email_change_notification(new_email)
    |> Helpers.ok()
  end

  defp insert_email_change_notification(user_id, new_email) do
    %{
      "action" => "send_email_change_notification",
      "user_id" => user_id,
      "new_email" => new_email
    }
    |> EmailWorker.new(
      unique: [
        period: 600,
        fields: [:args, :queue],
        keys: [:action, :user_id, :new_email]
      ]
    )
    |> Helpers.insert(user_id: user_id)
  end

  @doc """
  Schedules confirmation emails after a successful email change.

  Enqueues a job to send confirmations to both the old and new email
  addresses. Uses a 1-hour uniqueness window.
  """
  @spec schedule_email_change_confirmations(term(), String.t(), String.t()) ::
          :ok | {:error, term()}
  def schedule_email_change_confirmations(user_id, old_email, new_email) do
    %{
      "action" => "send_email_change_confirmations",
      "user_id" => user_id,
      "old_email" => old_email,
      "new_email" => new_email
    }
    |> EmailWorker.new(
      unique: [
        period: 3600,
        fields: [:args, :queue],
        keys: [:action, :user_id, :old_email, :new_email]
      ]
    )
    |> Helpers.insert(user_id: user_id)
    |> Helpers.ok()
  end

  @doc """
  Schedules the notice that the owner's custom sender is failing, with its
  fixed status `category` (one of `DeliveryStatus.codes/0`).

  Carries no uniqueness of its own: `Tymeslot.EmailSending.DeliveryStatus`
  inserts it in the transaction that claims the notice the identity owes and
  the owner's 24-hour notice window, which is the guarantee that one failing
  episode sends at most one email.
  """
  @spec schedule_custom_sender_failing(pos_integer(), String.t()) :: :ok | {:error, term()}
  def schedule_custom_sender_failing(user_id, category) do
    if category in DeliveryStatus.codes() do
      %{"action" => "send_custom_sender_failing", "user_id" => user_id, "category" => category}
      |> EmailWorker.new(priority: 0)
      |> Helpers.insert(user_id: user_id, category: category)
      |> Helpers.ok()
    else
      {:error, :unknown_category}
    end
  end

  @doc """
  Schedules the notice that a booking on the owner's pages was refused by
  their sending limit.

  Carries no uniqueness of its own:
  `Tymeslot.AccountLimits.SendingBudget.RefusedBookings` inserts it in the
  transaction that claims the owner's 24-hour notice window, which is the
  guarantee that the owner hears of such refusals at most once a day.
  """
  @spec schedule_bookings_refused_by_sending_limit(pos_integer()) :: :ok | {:error, term()}
  def schedule_bookings_refused_by_sending_limit(user_id) do
    %{"action" => "send_bookings_refused_by_sending_limit", "user_id" => user_id}
    |> EmailWorker.new()
    |> Helpers.insert(user_id: user_id)
    |> Helpers.ok()
  end

  @doc """
  Schedules the notice that the owner changed their custom sender, `change`
  being one of `CustomSenderChanged.owner_changes/0`; an operator purge has
  `schedule_custom_sender_purged/1`.

  The dashboard switches a sender on straight after a test saves it, so a
  save that leaves the sender switched off (`awaiting_activation: true`) is
  held for #{@activation_window_seconds} seconds, and an `"enabled"` change
  inside that window joins the held notice rather than sending a second
  email. Every other change is its own email, sent at once.
  """
  @spec schedule_custom_sender_changed(pos_integer(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def schedule_custom_sender_changed(user_id, change, opts \\ []) do
    if change in CustomSenderChanged.owner_changes() do
      {marker, job_opts} =
        activation_options(change, Keyword.get(opts, :awaiting_activation, false))

      %{"action" => "send_custom_sender_changed", "user_id" => user_id, "change" => change}
      |> Map.merge(marker)
      |> EmailWorker.new(job_opts)
      |> Helpers.insert(user_id: user_id, change: change)
      |> Helpers.ok()
    else
      {:error, :unknown_change}
    end
  end

  # Only a held save notice and an activation carry the "activation" arg, so
  # an activation joins nothing else that happens to be scheduled, such as a
  # notice snoozed by an open mail circuit.
  defp activation_options("enabled", _awaiting_activation) do
    {%{"activation" => true},
     unique: [period: :infinity, states: [:scheduled], keys: [:action, :user_id, :activation]]}
  end

  defp activation_options(_change, true),
    do: {%{"activation" => true}, schedule_in: @activation_window_seconds}

  defp activation_options(_change, false), do: {%{}, []}

  @doc """
  Schedules the purge notice of each `{user_id, change}`, `change` being one of
  `CustomSenderChanged.operator_changes/0`, in one insert, for an operator
  purge working through every identity. It logs nothing per owner: the purge
  logs its own counts.
  """
  @spec schedule_custom_sender_purged([{pos_integer(), String.t()}]) :: :ok
  def schedule_custom_sender_purged(notices) when is_list(notices) do
    notices
    |> Enum.map(fn {user_id, change} ->
      EmailWorker.new(%{
        "action" => "send_custom_sender_changed",
        "user_id" => user_id,
        "change" => change
      })
    end)
    |> Oban.insert_all()

    :ok
  end
end
