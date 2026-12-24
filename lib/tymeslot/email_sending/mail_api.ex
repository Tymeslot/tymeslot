defmodule Tymeslot.EmailSending.MailApi do
  @moduledoc """
  Sends a message through a mail provider's HTTP API, for the providers whose
  API takes the message as MIME (`Google.Gmail`, `Microsoft.Graph`).

  The message is the one Tymeslot builds for SMTP, so a calendar invitation
  keeps its `method=REQUEST` part. A provider supplies its request and the
  meaning of its refusals; what a lost connection or a refused token means is
  the same for each, and decided here.

  Errors are fixed atoms. A reply, which may quote addresses, and the token
  never leave the provider's module and this one.
  """

  alias Swoosh.Adapters.SMTP.Helpers
  alias Swoosh.Email
  alias Tymeslot.EmailSending.Tokens
  alias Tymeslot.Infrastructure.{AddressFamilyFallback, Config}

  # Within the transport's send deadline, which stops a request that outlives
  # these.
  @send_options [
    connect_options: [timeout: 4_000],
    receive_timeout: 15_000,
    request_timeout: 15_000,
    redirect: false
  ]

  @type send_error ::
          :access_token_rejected
          | :reconnect_required
          | :recipient_rejected
          | :no_mailbox
          | :rate_limited
          | :sending_limit_reached
          | :provider_unavailable
          | :ambiguous_timeout
          | :delivery_failed

  @type request :: %{url: String.t(), content_type: String.t(), body: iodata()}

  @doc """
  Sends `email` with `token`: `build` turns its MIME into the provider's
  request, and `refusal` names the error a non-2xx status and body stand for.

  A refused token is `:access_token_rejected`, which a refresh may cure,
  unless it was issued just now: then only reconnecting can help.
  """
  @spec send_mail(
          Email.t(),
          Tokens.token(),
          (binary() -> request()),
          (pos_integer(), term() -> send_error())
        ) :: {:ok, :accepted} | {:error, send_error()}
  def send_mail(%Email{} = email, %{access_token: access_token, fresh?: fresh?}, build, refusal) do
    with {:ok, mime} <- encode(email) do
      %{url: url, content_type: content_type, body: body} = build.(mime)
      headers = [{"Content-Type", content_type}]

      case :post |> request(url, body, access_token, headers, @send_options) |> result(refusal) do
        {:error, :access_token_rejected} when fresh? -> {:error, :reconnect_required}
        result -> result
      end
    end
  end

  @doc "One request with `access_token` as its bearer."
  @spec request(atom(), String.t(), iodata(), String.t(), [{String.t(), String.t()}], keyword()) ::
          {:ok, map()} | {:error, term()}
  def request(method, url, body, access_token, headers, options) do
    Config.http_client_module().request(
      method,
      url,
      body,
      [{"Authorization", "Bearer " <> access_token} | headers],
      options
    )
  end

  @doc """
  `value` when it has the shape of a provider's fixed error identifier, and
  nil otherwise, so that nothing else in its place is ever logged.
  """
  @spec identifier(term()) :: String.t() | nil
  def identifier(value) when is_binary(value),
    do: if(Regex.match?(~r/\A[A-Za-z_.]{1,80}\z/, value), do: value)

  def identifier(_value), do: nil

  # Both APIs take the recipients from the message's own headers, Bcc included.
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

  defp result({:ok, %{status: status}}, _refusal) when status in 200..299, do: {:ok, :accepted}
  defp result({:ok, %{status: status, body: body}}, refusal), do: {:error, refusal.(status, body)}

  # A connection lost once the request is under way leaves open whether the
  # provider took the message, whatever the reason given. An error without a
  # reason is the client's own, raised before it sent anything.
  defp result({:error, %{reason: _reason}} = error, _refusal) do
    if AddressFamilyFallback.never_connected?(error),
      do: {:error, :provider_unavailable},
      else: {:error, :ambiguous_timeout}
  end

  defp result({:error, _reason}, _refusal), do: {:error, :provider_unavailable}
end
