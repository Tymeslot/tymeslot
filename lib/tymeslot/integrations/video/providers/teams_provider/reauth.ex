defmodule Tymeslot.Integrations.Video.Providers.TeamsProvider.Reauth do
  @moduledoc """
  Decides when a Microsoft Teams integration needs reconnecting, and records
  it: a grant Microsoft no longer honours, and one given without the permission
  a Teams meeting needs. Both show the "Reconnect required" badge, and neither
  is mended by a retry.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Video.NeedsReauth

  require Logger

  @type config :: %{optional(atom()) => term()}

  # Teams meetings are made through calendar events.
  @required_scope "Calendars.ReadWrite"

  @doc """
  Checks the integration's stored grant for the permission every Teams call
  needs.

  Flags the integration and returns `{:error, :insufficient_scope}` when it is
  missing: the consent only changes when the owner reconnects, so a caller
  gives up or waits for that rather than retrying.
  """
  @spec validate_scope(config()) :: {:ok, :valid} | {:error, :insufficient_scope}
  def validate_scope(config) do
    stored_scope = Map.get(config, :oauth_scope) || ""

    if String.contains?(String.downcase(stored_scope), String.downcase(@required_scope)) do
      {:ok, :valid}
    else
      Logger.error("Teams integration missing required scope",
        stored_scope: stored_scope,
        required_scope: @required_scope
      )

      NeedsReauth.flag(config,
        label: "Teams",
        event: "teams_missing_scope",
        cause: :missing_scope,
        message:
          dgettext_noop(
            "integrations_video",
            "Microsoft Teams was connected without permission to create meetings. Please reconnect your Teams account and allow access to your calendar."
          )
      )

      {:error, :insufficient_scope}
    end
  end

  @doc """
  Flags the integration when Graph answered a call with a 401, and passes the
  result on.

  The access token was rejected even though it had survived token validation
  and refresh, which means server-side revocation or a consent withdrawal. The
  owner sees the "Reconnect required" badge at once, rather than after the next
  health check.
  """
  @spec flag_on_unauthorized(result, config()) :: result when result: term()
  def flag_on_unauthorized({:error, {:http_error, 401, _message}} = error, config) do
    flag_revoked_token(config)
    error
  end

  def flag_on_unauthorized(result, _config), do: result

  @doc "Flags a grant Microsoft refuses."
  @spec flag_revoked_token(config()) :: :ok
  def flag_revoked_token(config) do
    NeedsReauth.flag(config,
      label: "Teams",
      event: "teams_token_revoked",
      cause: :expired_grant,
      message:
        dgettext_noop(
          "integrations_video",
          "Microsoft Teams access was revoked. Please reconnect your Teams account."
        )
    )
  end
end
