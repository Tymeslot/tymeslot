defmodule Tymeslot.EmailSendingTestHelpers do
  @moduledoc "Shared SMTP dashboard setup actions and encrypted settings fixtures."

  use TymeslotWeb, :verified_routes

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers, only: [setup_dashboard_user: 2]
  import Tymeslot.Factory, only: [insert: 2]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending.SendingIdentitySchema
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
