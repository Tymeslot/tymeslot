defmodule Tymeslot.EmailSending.TestMessage do
  @moduledoc """
  The one message an identity has to send successfully before it is saved,
  addressed to its owner's account email.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Swoosh.Email
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending.{AccountProvider, Connections, SendingIdentitySchema, Transport}
  alias Tymeslot.Security.RateLimiter

  @doc """
  Sends the test as `candidate`, with its transport `credentials`, to `owner`:
  the freshly loaded, verified account, so only its current email can be the
  recipient.

  Charges the owner's test budget, then shares the connection slots of their
  booking emails. `{:error, :rate_limited}` for either: to the owner, who can
  only try again in a while, a spent budget and a busy account are the same.
  """
  @spec deliver(UserSchema.t(), SendingIdentitySchema.t(), map()) ::
          {:ok, term()} | {:error, atom()}
  def deliver(%UserSchema{id: user_id} = owner, %SendingIdentitySchema{} = candidate, credentials) do
    with :ok <- charge(user_id) do
      user_id
      |> Connections.with_owner(
        fn -> Transport.deliver(email(owner, candidate), credentials) end,
        candidate.method
      )
      |> slot_refusal()
    end
  end

  defp slot_refusal({:error, :no_free_slot}), do: {:error, :rate_limited}
  defp slot_refusal(result), do: result

  defp charge(user_id) do
    case RateLimiter.consume(:custom_sender_test, user_id, 1) do
      :ok -> :ok
      {:error, {:rate_limited, _remaining}} -> {:error, :rate_limited}
    end
  end

  defp email(owner, candidate) do
    {subject, body} = copy(candidate.method)

    Email.new()
    |> Email.from({candidate.from_name, candidate.from_address})
    |> Email.to(owner.email)
    |> Email.subject(subject)
    |> Email.text_body(body)
  end

  defp copy(:smtp) do
    {dgettext("dashboard_email_sending", "SMTP sending test"),
     dgettext("dashboard_email_sending", "Your SMTP server accepted this test message.")}
  end

  defp copy(method) do
    {dgettext("dashboard_email_sending", "Email sending test"),
     dgettext(
       "dashboard_email_sending",
       "Your %{provider} account can now send your booking emails.",
       provider: AccountProvider.name(method)
     )}
  end
end
