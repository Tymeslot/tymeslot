defmodule Tymeslot.Emails.Shared.Urls do
  @moduledoc """
  App URL building helpers for Tymeslot emails.
  """

  alias Tymeslot.Utils.UrlBuilder

  @doc """
  Gets the application URL from configuration.
  """
  @spec get_app_url() :: String.t()
  def get_app_url, do: UrlBuilder.base_url()

  @doc """
  Builds a full URL for a given path, adding the leading slash when the caller
  omitted it.

  Delegates to `Tymeslot.Utils.UrlBuilder.build_url/1` so email links and the
  rest of the application cannot drift apart on how a path is joined to the
  base URL.
  """
  @spec build_url(String.t()) :: String.t()
  defdelegate build_url(path), to: UrlBuilder

  @doc "The dashboard's overview, where an organiser lands."
  @spec dashboard_url() :: String.t()
  def dashboard_url, do: UrlBuilder.build_url("/dashboard")

  @doc "Automation, where an owner manages their webhooks, Slack and Telegram."
  @spec automation_url() :: String.t()
  def automation_url, do: UrlBuilder.build_url("/dashboard/automation")

  @doc "Profile > Email sending, where an owner fixes or removes their custom sender."
  @spec email_sending_settings_url() :: String.t()
  def email_sending_settings_url,
    do: UrlBuilder.build_url("/dashboard/settings#email-sending-settings")
end
