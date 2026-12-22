defmodule Tymeslot.EmailSending.Microsoft.Graph do
  @moduledoc """
  The two Microsoft Graph calls sending needs: whose account a token belongs
  to, and sending a message as it.

  The message goes out as the MIME Tymeslot builds for SMTP, so a calendar
  invitation keeps its `method=REQUEST` part; Graph's JSON message format has
  no place for one. Graph keeps a copy in the account's Sent Items.

  Errors are fixed atoms. A reply, which may quote addresses, and the token
  never leave this module; only Graph's own error code is logged.
  """

  alias Swoosh.Adapters.SMTP.Helpers
  alias Swoosh.Email
  alias Tymeslot.EmailSending.Microsoft.Tokens
  alias Tymeslot.Infrastructure.{AddressFamilyFallback, Config}

  require Logger

  @base_url "https://graph.microsoft.com/v1.0"

  @account_options [receive_timeout: 10_000, request_timeout: 10_000, redirect: false]
  # Within the transport's send deadline, which stops a request that outlives
  # these.
  @send_options [
    connect_options: [timeout: 4_000],
    receive_timeout: 15_000,
    request_timeout: 15_000,
    redirect: false
  ]

  @invalid_recipient_codes ["ErrorInvalidRecipients", "ErrorInvalidRecipientsException"]

  @type account :: %{id: String.t(), email: String.t(), name: String.t() | nil}
  @type send_error ::
          :access_token_rejected
          | :reconnect_required
          | :recipient_rejected
          | :rate_limited
          | :provider_unavailable
          | :ambiguous_timeout
          | :delivery_failed

  @doc """
  The account `access_token` belongs to, with the address it sends from: its
  mailbox's primary address, or its sign-in name where Graph reports none, as
  it does for some personal accounts.
  """
  @spec account(String.t()) :: {:ok, account()} | {:error, :connect_failed | :no_mailbox}
  def account(access_token) do
    url =
      @base_url <> "/me?" <> URI.encode_query("$select": "id,mail,userPrincipalName,displayName")

    with {:ok, %{status: 200, body: body}} <-
           request(:get, url, "", access_token, [], @account_options),
         {:ok, %{"id" => id} = me} when is_binary(id) and id != "" <- Jason.decode(body) do
      case present(me["mail"]) || present(me["userPrincipalName"]) do
        nil -> {:error, :no_mailbox}
        email -> {:ok, %{id: id, email: email, name: present(me["displayName"])}}
      end
    else
      other ->
        log_refusal("Reading the Microsoft account failed", other)
        {:error, :connect_failed}
    end
  end

  @doc """
  Sends `email` as the account `token` belongs to.

  A refused token is `:access_token_rejected`, which a refresh may cure,
  unless it was issued just now: then only reconnecting can help.
  """
  @spec send_mail(Email.t(), Tokens.token()) :: {:ok, :accepted} | {:error, send_error()}
  def send_mail(%Email{} = email, %{access_token: access_token, fresh?: fresh?}) do
    with {:ok, mime} <- encode(email) do
      headers = [{"Content-Type", "text/plain"}]

      case send_result(
             request(
               :post,
               @base_url <> "/me/sendMail",
               Base.encode64(mime),
               access_token,
               headers,
               @send_options
             )
           ) do
        {:error, :access_token_rejected} when fresh? -> {:error, :reconnect_required}
        result -> result
      end
    end
  end

  # Graph takes the recipients from the message's own headers, Bcc included.
  defp encode(email) do
    case Helpers.safe_body(email, keep_bcc: true) do
      {:ok, mime} -> {:ok, mime}
      {:error, {:invalid_address, address}} -> {:error, invalid_address(email, address)}
      {:error, _reason} -> {:error, :delivery_failed}
    end
  end

  defp invalid_address(%Email{to: to, cc: cc, bcc: bcc}, address) do
    if Enum.any?(to ++ cc ++ bcc, fn {_name, recipient} -> recipient == address end),
      do: :recipient_rejected,
      else: :delivery_failed
  end

  defp request(method, url, body, access_token, headers, options) do
    Config.http_client_module().request(
      method,
      url,
      body,
      [{"Authorization", "Bearer " <> access_token} | headers],
      options
    )
  end

  defp send_result({:ok, %{status: status}}) when status in 200..299, do: {:ok, :accepted}

  defp send_result({:ok, %{status: status}} = response) do
    code = error_code(response)
    Logger.warning("Microsoft refused a message", status: status, error_code: code)
    {:error, refusal(status, code)}
  end

  # A connection lost once the request is under way leaves open whether Graph
  # took the message, whatever the reason given. An error without a reason is
  # the client's own, raised before it sent anything.
  defp send_result({:error, %{reason: _reason}} = error) do
    if AddressFamilyFallback.never_connected?(error),
      do: {:error, :provider_unavailable},
      else: {:error, :ambiguous_timeout}
  end

  defp send_result({:error, _reason}), do: {:error, :provider_unavailable}

  defp refusal(401, _code), do: :access_token_rejected
  defp refusal(400, code) when code in @invalid_recipient_codes, do: :recipient_rejected
  defp refusal(429, _code), do: :rate_limited
  defp refusal(504, _code), do: :ambiguous_timeout
  defp refusal(status, _code) when status >= 500, do: :provider_unavailable
  defp refusal(_status, _code), do: :delivery_failed

  defp log_refusal(message, {:ok, %{status: status}} = response),
    do: Logger.warning(message, status: status, error_code: error_code(response))

  defp log_refusal(message, _no_usable_response), do: Logger.warning(message)

  # Graph's codes are fixed identifiers; anything else in their place is
  # dropped rather than logged.
  defp error_code({:ok, %{body: body}}) when is_binary(body) do
    with {:ok, %{"error" => %{"code" => code}}} when is_binary(code) <- Jason.decode(body),
         true <- Regex.match?(~r/\A[A-Za-z_.]{1,80}\z/, code) do
      code
    else
      _unrecognised -> nil
    end
  end

  defp error_code(_response), do: nil

  defp present(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp present(_value), do: nil
end
