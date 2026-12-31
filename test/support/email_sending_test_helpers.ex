defmodule Tymeslot.EmailSendingTestHelpers do
  @moduledoc "Shared custom sender dashboard setup actions and encrypted settings fixtures."

  use TymeslotWeb, :verified_routes

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 2]
  import Tymeslot.DashboardTestHelpers, only: [setup_dashboard_user: 2]
  import Tymeslot.Factory, only: [insert: 2]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption

  @endpoint TymeslotWeb.Endpoint

  @doc """
  Inserts a custom sender owner who has already acknowledged how custom
  sending works, so setup opens directly and test-and-save is allowed.
  """
  @spec custom_sender_owner(keyword()) :: UserSchema.t()
  def custom_sender_owner(attrs \\ []) do
    insert(
      :user,
      Keyword.put_new(attrs, :custom_sender_acknowledged_at, DateTime.utc_now(:second))
    )
  end

  @doc """
  `DashboardTestHelpers.setup_dashboard_user/2` for a custom sender owner who
  has already acknowledged how custom sending works.
  """
  @spec setup_custom_sender_dashboard_user(map()) :: {:ok, keyword()}
  def setup_custom_sender_dashboard_user(context),
    do: setup_dashboard_user(context, custom_sender_acknowledged_at: DateTime.utc_now(:second))

  @doc "Opens SMTP setup through its switch when the authenticated page starts collapsed."
  @spec open_smtp_settings(Plug.Conn.t()) :: {:ok, Phoenix.LiveViewTest.View.t(), String.t()}
  def open_smtp_settings(conn) do
    {:ok, view, html} = live(conn, ~p"/dashboard/settings")

    html =
      if has_element?(view, "#use-custom-smtp[aria-checked='false']"),
        do: view |> element("#use-custom-smtp") |> render_click(),
        else: html

    {:ok, view, html}
  end

  @doc """
  The ids of everything the email sending section lets its owner press, in
  page order (`nil` for a control without one). Asserting the whole list says
  what is not offered too, whatever id or event a new control would have.
  """
  @spec offered_controls(Phoenix.LiveViewTest.View.t()) :: [String.t() | nil]
  def offered_controls(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("#email-sending-settings")
    |> Floki.find("button, a[href], input[type='submit'], input[type='button'], [phx-click]")
    |> Enum.map(fn element -> element |> List.wrap() |> Floki.attribute("id") |> List.first() end)
  end

  @doc "Inserts a tested, disabled identity with caller-supplied fixture credentials."
  @spec saved_smtp_settings(UserSchema.t(), map(), keyword()) :: SendingIdentitySchema.t()
  def saved_smtp_settings(user, attrs, overrides \\ []) do
    settings = %{
      user_id: user.id,
      host: Map.fetch!(attrs, "host"),
      port: 587,
      security: :starttls,
      from_address: Map.fetch!(attrs, "from_address"),
      from_name: Map.fetch!(attrs, "from_name"),
      enabled: false,
      revision: 1,
      tested_revision: 1,
      tested_at: DateTime.utc_now()
    }

    SendingIdentitySchema
    |> struct!(Enum.concat(settings, overrides))
    |> put_credentials(Map.fetch!(attrs, "username"), Map.fetch!(attrs, "password"))
    |> Repo.insert!()
  end

  @doc """
  ExUnit `setup` callback: offers sending through Microsoft to the calling
  test alone, with an OAuth client, and routes its HTTP requests through
  `Tymeslot.Test.OAuthProviderStub`.
  """
  @spec offer_microsoft_sending(map()) :: :ok
  def offer_microsoft_sending(_context \\ %{}) do
    with_scoped_config(:tymeslot,
      custom_sender_enabled: true,
      custom_sender_microsoft_enabled: true,
      outlook_oauth: [
        client_id: "microsoft-client",
        client_secret: "microsoft-secret",
        state_secret: "microsoft-state-secret"
      ],
      http_client_module: HTTPClient,
      req_test_plug: {Req.Test, :tymeslot_http}
    )

    :ok
  end

  @doc "As `offer_microsoft_sending/1`, for sending through Google."
  @spec offer_google_sending(map()) :: :ok
  def offer_google_sending(_context \\ %{}) do
    with_scoped_config(:tymeslot,
      custom_sender_enabled: true,
      custom_sender_google_enabled: true,
      google_oauth: [
        client_id: "google-client",
        client_secret: "google-secret",
        state_secret: "google-state-secret"
      ],
      http_client_module: HTTPClient,
      req_test_plug: {Req.Test, :tymeslot_http}
    )

    :ok
  end

  @doc "An unsigned id token carrying `claims`, as a token endpoint returns it."
  @spec id_token(map()) :: String.t()
  def id_token(claims) do
    Enum.map_join([%{"alg" => "RS256"}, claims, "signature"], ".", fn part ->
      part |> Jason.encode!() |> Base.url_encode64(padding: false)
    end)
  end

  @doc """
  Inserts a tested, enabled Google identity; `overrides` as for
  `saved_microsoft_identity/2`.
  """
  @spec saved_google_identity(UserSchema.t(), keyword()) :: SendingIdentitySchema.t()
  def saved_google_identity(user, overrides \\ []) do
    saved_account_identity(
      %SendingIdentitySchema{
        user_id: user.id,
        method: :google,
        provider_account_id: "google-account-#{user.id}",
        oauth_scope: "openid https://www.googleapis.com/auth/gmail.send"
      },
      overrides
    )
  end

  @doc """
  Inserts a tested, enabled Microsoft identity. `access_token:` and
  `refresh_token:` set the plaintext tokens; every other override is a column.
  """
  @spec saved_microsoft_identity(UserSchema.t(), keyword()) :: SendingIdentitySchema.t()
  def saved_microsoft_identity(user, overrides \\ []) do
    saved_account_identity(
      %SendingIdentitySchema{
        user_id: user.id,
        method: :microsoft,
        provider_account_id: "microsoft-account-#{user.id}",
        oauth_scope: "https://graph.microsoft.com/Mail.Send"
      },
      overrides
    )
  end

  defp saved_account_identity(account, overrides) do
    {tokens, columns} = Keyword.split(overrides, [:access_token, :refresh_token])

    identity =
      account
      |> struct!(
        provider_account_email: "host@example.com",
        token_expires_at: DateTime.add(DateTime.utc_now(), 3600),
        from_address: "host@example.com",
        from_name: "Contoso host",
        enabled: true,
        revision: 1,
        tested_revision: 1,
        tested_at: DateTime.utc_now()
      )
      |> struct!(columns)

    identity
    |> struct!(
      access_token_encrypted:
        encrypted_token(identity, :access_token, tokens[:access_token] || "stored-access-token"),
      refresh_token_encrypted:
        encrypted_token(
          identity,
          :refresh_token,
          tokens[:refresh_token] || "stored-refresh-token"
        )
    )
    |> Repo.insert!()
  end

  defp encrypted_token(identity, field, token),
    do: Encryption.encrypt(token, SendingIdentitySchema.token_context(identity, field))

  @doc """
  `identity` with both credential columns encrypted under the context the
  application writes them with, bound to its owner, host and port.
  """
  @spec put_credentials(SendingIdentitySchema.t(), String.t(), String.t()) ::
          SendingIdentitySchema.t()
  def put_credentials(%SendingIdentitySchema{} = identity, username, password),
    do: struct!(identity, encrypted_credentials(identity, username, password))

  @doc """
  Both credential columns for an identity on `server` (a map holding its
  `user_id`, `host` and `port`), encrypted under the context the application
  writes them with.
  """
  @spec encrypted_credentials(map(), String.t(), String.t()) :: keyword(binary())
  def encrypted_credentials(server, username, password) do
    [
      username_encrypted:
        Encryption.encrypt(username, SendingIdentitySchema.credential_context(server, :username)),
      password_encrypted:
        Encryption.encrypt(password, SendingIdentitySchema.credential_context(server, :password))
    ]
  end
end
