defmodule Tymeslot.Utils.UrlBuilder do
  @moduledoc """
  Utility module for building application URLs consistently.

  This module delegates to the Endpoint configuration for scheme, host, and port.
  All URL generation is built on top of `TymeslotWeb.Endpoint.url/0`, which means:
  - The `:url` config in `config/config.exs`, `config/dev.exs`, `config/test.exs`, etc.
    determines the scheme, host, and port used in generated URLs.
  - For email links and redirects, ensure the Endpoint `:url` config matches the URL
    clients will actually use to access the application.

  See `config/dev.exs` for dev setup and `config/runtime.exs` for production setup.
  """

  alias TymeslotWeb.Endpoint

  @typedoc "A dashboard page an email or notification links to."
  @type dashboard_page ::
          :home
          | :integrations
          | :meeting_settings
          | :meetings
          | :pages
          | :payments
          | :polls
          | :settings

  @dashboard_paths %{
    home: "/dashboard",
    integrations: "/dashboard/integrations",
    meeting_settings: "/dashboard/meeting-settings",
    meetings: "/dashboard/meetings",
    pages: "/dashboard/pages",
    payments: "/dashboard/payments",
    polls: "/dashboard/polls",
    settings: "/dashboard/settings"
  }

  @doc """
  Builds the base URL for the application based on environment configuration.

  ## Examples
      iex> UrlBuilder.base_url()
      "https://example.com"

      iex> UrlBuilder.base_url()
      "http://localhost:4000"
  """
  @spec base_url() :: String.t()
  def base_url do
    # Use Endpoint.url() as the single source of truth
    # The Endpoint respects the :url config (scheme, host, port) from config files
    Endpoint.url()
  end

  @doc """
  The host name the application serves, from the endpoint's `:url` config.

  Raises when the endpoint is not running.
  """
  @spec host() :: String.t()
  def host, do: Endpoint.host()

  @doc """
  Builds a full URL for a given path.

  ## Examples
      iex> UrlBuilder.build_url("/email-change/abc123")
      "https://example.com/email-change/abc123"
  """
  @spec build_url(String.t()) :: String.t()
  def build_url(path) when is_binary(path) do
    base = base_url()

    path = if String.starts_with?(path, "/"), do: path, else: "/#{path}"

    "#{base}#{path}"
  end

  @doc """
  Builds a host's public booking page URL.

  Falls back to the bare application URL when the host has no username yet, so
  callers always have a link that resolves rather than a dead path.

  ## Examples
      iex> UrlBuilder.booking_url("johndoe")
      "https://example.com/johndoe"
  """
  @spec booking_url(String.t() | nil) :: String.t()
  def booking_url(username) when is_binary(username) and username != "" do
    build_url("/#{username}")
  end

  def booking_url(_no_username), do: base_url()

  @doc """
  Builds an email change verification URL.
  """
  @spec email_change_url(String.t()) :: String.t()
  def email_change_url(token) when is_binary(token) do
    build_url("/email-change/#{token}")
  end

  @doc """
  Builds an email verification URL.
  """
  @spec email_verification_url(String.t()) :: String.t()
  def email_verification_url(token) when is_binary(token) do
    build_url("/auth/verify-complete/#{token}")
  end

  @doc """
  Builds a password reset URL.
  """
  @spec password_reset_url(String.t()) :: String.t()
  def password_reset_url(token) when is_binary(token) do
    build_url("/auth/reset-password/#{token}")
  end

  @doc """
  Builds the URL an invited user follows to accept an invitation.
  """
  @spec invitation_url(String.t()) :: String.t()
  def invitation_url(token) when is_binary(token) do
    build_url("/auth/invitation/#{token}")
  end

  @doc """
  Builds the URL of a dashboard page, with `query` as its query string.

  ## Examples
      iex> UrlBuilder.dashboard_url(:integrations, tab: "calendars")
      "https://example.com/dashboard/integrations?tab=calendars"
  """
  @spec dashboard_url(dashboard_page(), keyword()) :: String.t()
  def dashboard_url(page, query \\ []) do
    @dashboard_paths
    |> Map.fetch!(page)
    |> with_query(query)
    |> build_url()
  end

  @doc "Every page `dashboard_url/2` builds a link to."
  @spec dashboard_pages() :: [dashboard_page()]
  def dashboard_pages, do: Map.keys(@dashboard_paths)

  @doc """
  Builds the sign-in page URL.
  """
  @spec sign_in_url() :: String.t()
  def sign_in_url, do: build_url("/auth/login")

  @doc """
  Builds the URL of the page where a user asks for a password reset email.
  """
  @spec password_reset_request_url() :: String.t()
  def password_reset_request_url, do: build_url("/auth/reset-password")

  @doc """
  Builds the URL a social sign-up follows to confirm the new account.
  """
  @spec oauth_signup_confirmation_url(String.t()) :: String.t()
  def oauth_signup_confirmation_url(token) when is_binary(token) do
    build_url("/auth/oauth/confirm/#{token}")
  end

  @doc """
  Builds the URL of the form that reports `username`'s pages for abuse, with
  `query` naming the poll (`poll:`) or meeting (`meeting:`) it is about.
  """
  @spec abuse_report_url(String.t(), keyword()) :: String.t()
  def abuse_report_url(username, query \\ []) when is_binary(username) do
    "/report/#{username}"
    |> with_query(query)
    |> build_url()
  end

  @doc """
  Builds a poll's public voting page URL, with `query` as its query string
  (`p: participant_token` for an invitee's personal link).
  """
  @spec poll_url(String.t(), String.t(), keyword()) :: String.t()
  def poll_url(username, poll_token, query \\ [])
      when is_binary(username) and is_binary(poll_token) do
    "/#{username}/poll/#{poll_token}"
    |> with_query(query)
    |> build_url()
  end

  defp with_query(path, []), do: path
  defp with_query(path, query), do: path <> "?" <> URI.encode_query(query)
end
