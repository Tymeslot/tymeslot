defmodule Tymeslot.EmailSending.Google.Gmail do
  @moduledoc """
  Sends a message through the Gmail API, as the account a token belongs to.

  Gmail keeps a copy in the account's Sent folder. Only its own error reason is
  logged; see `MailApi` for what every provider shares.
  """

  alias Swoosh.Email
  alias Tymeslot.EmailSending.MailApi
  alias Tymeslot.EmailSending.Tokens

  require Logger

  @send_url "https://gmail.googleapis.com/gmail/v1/users/me/messages/send"

  @quota_reasons ~w(rateLimitExceeded userRateLimitExceeded dailyLimitExceeded quotaExceeded)

  @doc "Sends `email` as the account `token` belongs to; see `MailApi.send_mail/4`."
  @spec send_mail(Email.t(), Tokens.token()) ::
          {:ok, :accepted} | {:error, MailApi.send_error()}
  def send_mail(email, token), do: MailApi.send_mail(email, token, &build/1, &refusal/2)

  defp build(mime) do
    %{
      url: @send_url,
      content_type: "application/json",
      body: Jason.encode!(%{raw: Base.url_encode64(mime)})
    }
  end

  defp refusal(status, body) do
    {reason, message} = error(body)
    Logger.warning("Google refused a message", status: status, error_code: reason)
    refusal_error(status, reason, message)
  end

  defp refusal_error(401, _reason, _message), do: :access_token_rejected

  # Sending too fast passes in moments; the account's own limit on sending can
  # last for hours. The reason is the same for both, and only the text tells.
  defp refusal_error(429, _reason, message) do
    if message =~ ~r/\(mail sending\)/i, do: :sending_limit_reached, else: :rate_limited
  end

  defp refusal_error(403, reason, _message) when reason in @quota_reasons, do: :rate_limited
  # The owner took back the permission to send and left the rest.
  defp refusal_error(403, "insufficientPermissions", _message), do: :reconnect_required
  # A Google account need not have a Gmail mailbox.
  defp refusal_error(400, "failedPrecondition", _message), do: :no_mailbox

  # The reason is the same for a bad sender; only the text names the header.
  defp refusal_error(400, _reason, message) do
    if message =~ ~r/\Ainvalid (to|cc|bcc) header/i,
      do: :recipient_rejected,
      else: :delivery_failed
  end

  defp refusal_error(504, _reason, _message), do: :ambiguous_timeout
  defp refusal_error(status, _reason, _message) when status >= 500, do: :provider_unavailable
  defp refusal_error(_status, _reason, _message), do: :delivery_failed

  defp error(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{} = error}} -> {reason(error), message(error)}
      _unrecognised -> {nil, ""}
    end
  end

  defp error(_body), do: {nil, ""}

  defp reason(%{"errors" => [%{"reason" => reason} | _more]}), do: MailApi.identifier(reason)
  defp reason(%{"status" => status}), do: MailApi.identifier(status)
  defp reason(_error), do: nil

  defp message(%{"message" => message}) when is_binary(message), do: message
  defp message(_error), do: ""
end
