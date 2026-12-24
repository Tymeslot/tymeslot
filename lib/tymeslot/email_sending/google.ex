defmodule Tymeslot.EmailSending.Google do
  @moduledoc """
  Sending through a connected Google account.

  The consent asks for permission to send and for the account's name and
  address, and is kept apart from Calendar's and Meet's: without
  `include_granted_scopes`, the token it yields can send and nothing more.
  Google still treats all of an account's consents to the app as one grant, so
  revoking any of its tokens ends the others too (`GrantRevocation`).
  """

  @behaviour Tymeslot.EmailSending.AccountProvider

  alias Tymeslot.EmailSending.AccountProvider
  alias Tymeslot.EmailSending.Google.Gmail
  alias Tymeslot.Integrations.Shared.GoogleConfig
  alias Tymeslot.Integrations.Shared.OAuth.IdToken

  @impl AccountProvider
  def name, do: "Google"

  @impl AccountProvider
  def config, do: GoogleConfig

  @impl AccountProvider
  def callback_path, do: "/auth/google/sending/callback"

  @impl AccountProvider
  def flow, do: :google_sending

  @impl AccountProvider
  def sending_scope,
    do: Enum.map_join([:openid, :email, :profile, :send], " ", &GoogleConfig.scope/1)

  # Google hands out a refresh token only from its consent screen, which it
  # skips for an account that has already agreed.
  @impl AccountProvider
  def authorize_params, do: %{access_type: "offline", prompt: "consent select_account"}

  @impl AccountProvider
  def token_scope, do: nil

  # Six months.
  @impl AccountProvider
  def refresh_token_days, do: 180

  # The consent page has a tick box for sending, which the owner can leave
  # empty and still go on.
  @impl AccountProvider
  def send_granted?(scope), do: GoogleConfig.scope(:send) in String.split(scope)

  # Reading the address from Gmail would need permission to read mail, so it
  # comes from the id token.
  @impl AccountProvider
  def account(%{id_token: id_token}) do
    case IdToken.decode(id_token) do
      {:ok, %{sub: id, email: email, name: name}} when is_binary(id) and id != "" ->
        if is_binary(email) and email != "",
          do: {:ok, %{id: id, email: email, name: name}},
          else: {:error, :no_mailbox}

      _unreadable ->
        {:error, :connect_failed}
    end
  end

  @impl AccountProvider
  defdelegate send_mail(email, token), to: Gmail
end
