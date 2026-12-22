defmodule Tymeslot.EmailSending.Microsoft.Graph do
  @moduledoc """
  The two Microsoft Graph calls sending needs: whose account a token belongs
  to, and sending a message as it.

  The message goes out as MIME: Graph's JSON message format has no place for
  the `method=REQUEST` part of a calendar invitation. Graph keeps a copy in
  the account's Sent Items. Only its own error code is logged; see `MailApi`
  for what every provider shares.
  """

  alias Swoosh.Email
  alias Tymeslot.EmailSending.AccountProvider
  alias Tymeslot.EmailSending.MailApi
  alias Tymeslot.EmailSending.Tokens

  require Logger

  @base_url "https://graph.microsoft.com/v1.0"

  @account_options [receive_timeout: 10_000, request_timeout: 10_000, redirect: false]

  @invalid_recipient_codes ["ErrorInvalidRecipients", "ErrorInvalidRecipientsException"]

  @doc """
  The account `access_token` belongs to, with the address it sends from: its
  mailbox's primary address, or its sign-in name where Graph reports none, as
  it does for some personal accounts.
  """
  @spec account(String.t()) ::
          {:ok, AccountProvider.account()} | {:error, :connect_failed | :no_mailbox}
  def account(access_token) do
    url =
      @base_url <> "/me?" <> URI.encode_query("$select": "id,mail,userPrincipalName,displayName")

    with {:ok, %{status: 200, body: body}} <-
           MailApi.request(:get, url, "", access_token, [], @account_options),
         {:ok, %{"id" => id} = me} when is_binary(id) and id != "" <- Jason.decode(body) do
      case present(me["mail"]) || present(me["userPrincipalName"]) do
        nil -> {:error, :no_mailbox}
        email -> {:ok, %{id: id, email: email, name: present(me["displayName"])}}
      end
    else
      other ->
        log_unread_account(other)
        {:error, :connect_failed}
    end
  end

  @doc "Sends `email` as the account `token` belongs to; see `MailApi.send_mail/4`."
  @spec send_mail(Email.t(), Tokens.token()) ::
          {:ok, :accepted} | {:error, MailApi.send_error()}
  def send_mail(email, token), do: MailApi.send_mail(email, token, &build/1, &refusal/2)

  defp build(mime) do
    %{url: @base_url <> "/me/sendMail", content_type: "text/plain", body: Base.encode64(mime)}
  end

  defp refusal(status, body) do
    code = error_code(body)
    Logger.warning("Microsoft refused a message", status: status, error_code: code)
    refusal_error(status, code)
  end

  defp refusal_error(401, _code), do: :access_token_rejected

  defp refusal_error(400, code) when code in @invalid_recipient_codes, do: :recipient_rejected

  defp refusal_error(429, _code), do: :rate_limited
  defp refusal_error(504, _code), do: :ambiguous_timeout
  defp refusal_error(status, _code) when status >= 500, do: :provider_unavailable
  defp refusal_error(_status, _code), do: :delivery_failed

  defp log_unread_account({:ok, %{status: status, body: body}}) do
    Logger.warning("Reading the Microsoft account failed",
      status: status,
      error_code: error_code(body)
    )
  end

  defp log_unread_account(_no_usable_response),
    do: Logger.warning("Reading the Microsoft account failed")

  defp error_code(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"code" => code}}} -> MailApi.identifier(code)
      _unrecognised -> nil
    end
  end

  defp error_code(_body), do: nil

  defp present(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp present(_value), do: nil
end
