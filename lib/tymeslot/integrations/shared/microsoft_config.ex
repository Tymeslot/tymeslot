defmodule Tymeslot.Integrations.Shared.MicrosoftConfig do
  @moduledoc """
  Microsoft identity platform configuration for the Microsoft Graph
  integrations (Outlook calendar, Teams and sending email): client
  credentials, state secret, endpoints, and the scope each requests.

  Credentials are read through `Tymeslot.Integrations.Shared.OAuthConfig`
  (`:outlook_oauth` config, else `OUTLOOK_CLIENT_ID`,
  `OUTLOOK_CLIENT_SECRET`, `OUTLOOK_STATE_SECRET`).
  """

  @behaviour Tymeslot.Integrations.Shared.OAuthConfig

  alias Tymeslot.Integrations.Shared.OAuthConfig

  @base_url "https://login.microsoftonline.com/common/oauth2/v2.0"

  # Teams creates its meetings as events in the account's own calendar, and an
  # Outlook calendar connection starts with that calendar too, so both ask for
  # `Calendars.ReadWrite` only; `email` puts the account's address in the id
  # token.
  @scope "https://graph.microsoft.com/Calendars.ReadWrite https://graph.microsoft.com/User.Read offline_access openid profile email"

  # An Outlook calendar connection the host upgrades also reads and writes
  # calendars other people share with or delegate to the account. Graph lists
  # those under `/me/calendars` only once `Calendars.ReadWrite.Shared` is
  # granted. It is asked for only by that upgrade: Microsoft does not document
  # it as available to personal accounts, and an organisation that requires an
  # administrator to approve it would otherwise block every connection and
  # reconnection.
  @calendar_scope "#{@scope} https://graph.microsoft.com/Calendars.ReadWrite.Shared"

  # Sending email is consented to on its own: a calendar connection never asks
  # for it, and this one never asks for calendars. `User.Read` gives the
  # account's address, which the email is sent from.
  @sending_scope "https://graph.microsoft.com/Mail.Send https://graph.microsoft.com/User.Read offline_access"

  @doc "Whether the client id, client secret and state secret are all set."
  @spec configured?() :: boolean()
  def configured? do
    Enum.all?([:client_id, :client_secret, :state_secret], fn key ->
      match?({:ok, _value}, OAuthConfig.fetch(:microsoft, key))
    end)
  end

  @doc "The client id; raises when it is not configured."
  @spec client_id!() :: String.t()
  def client_id!, do: OAuthConfig.fetch!(:microsoft, :client_id)

  @impl OAuthConfig
  def fetch_client_id, do: OAuthConfig.fetch(:microsoft, :client_id)

  @impl OAuthConfig
  def fetch_client_secret, do: OAuthConfig.fetch(:microsoft, :client_secret)

  @doc "The secret that signs OAuth `state`; raises when it is not configured."
  @spec state_secret() :: String.t()
  def state_secret, do: OAuthConfig.fetch!(:microsoft, :state_secret)

  @doc "The authorisation endpoint the browser is sent to."
  @spec authorize_url() :: String.t()
  def authorize_url, do: "#{@base_url}/authorize"

  @impl OAuthConfig
  @doc "The token endpoint for code exchange and refresh."
  def token_url, do: "#{@base_url}/token"

  @doc """
  The scope Teams and a new Outlook calendar connection request: the
  account's own calendars only.
  """
  @spec scope() :: String.t()
  def scope, do: @scope

  @doc """
  The scope an Outlook calendar connection requests once the host upgrades
  it: `scope/0` plus access to the calendars shared with or delegated to the
  account.
  """
  @spec calendar_scope() :: String.t()
  def calendar_scope, do: @calendar_scope

  @doc "The scope a sending connection requests: to send as the account, and read who it is."
  @spec sending_scope() :: String.t()
  def sending_scope, do: @sending_scope

  @doc """
  The static Tenant ID used by Microsoft to identify all personal/consumer accounts.
  """
  @spec consumer_tenant_id() :: String.t()
  def consumer_tenant_id, do: "9188040d-6c67-4c5b-b112-36a304b66dad"
end
