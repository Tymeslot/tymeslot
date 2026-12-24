defmodule Tymeslot.Workers.ReauthOutcome do
  @moduledoc """
  Flags an integration for reconnection and answers with the value an Oban
  job should return.

  The flagging itself is `Tymeslot.Integrations.Shared.ReauthHandling`'s,
  which returns plain results; this module translates them for jobs.
  Discarding rather than returning `{:error, _}` is the point: retrying
  re-asks a question already answered, and an exhausted retry chain raises a
  permanent-failure admin alert about a condition no operator can fix. A flag
  that could not be recorded with its email is `{:error, _}` and is retried,
  though: without it the owner is never told why their integration stopped
  working.

  The discard reasons are part of the contract: workers declare
  `ReauthHandling.discard_reason/0` an expected outcome, and
  `Tymeslot.Integrations.Calendar.Auth.Jobs.TokenRefreshJob` parses the cause
  back out of the job's last error.
  """

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema

  @gone "Integration no longer exists"

  @type integration :: CalendarIntegrationSchema.t() | VideoIntegrationSchema.t()

  @doc """
  Flags `integration` for reauthentication with the diagnosis of
  `opts[:cause]` (a `t:Tymeslot.Integrations.Shared.ReauthHandling.cause/0`,
  `:credentials_undecryptable` by default), as for a job that met
  `{:error, :requires_reencryption, integration}` from a queries module.

  Discards with `ReauthHandling.discard_reason/0` once flagged, and when the
  integration's row is gone. Credentials under an encryption key missing from
  the keyring are not flagged (see `ReauthHandling.flag/3`): the job is
  discarded with `ReauthHandling.key_missing_discard_reason/0`.
  """
  @spec handle_reauth_required(integration(), keyword()) ::
          {:discard, String.t()} | {:error, String.t()}
  def handle_reauth_required(integration, opts \\ []) do
    cause = Keyword.get(opts, :cause, :credentials_undecryptable)

    case ReauthHandling.flag(kind(integration), integration, cause) do
      :ok -> {:discard, ReauthHandling.discard_reason()}
      {:error, :not_found} -> {:discard, @gone}
      {:error, :notification_failed} -> {:error, "Failed to flag integration for reauth"}
      {:error, :encryption_key_missing} -> {:discard, ReauthHandling.key_missing_discard_reason()}
    end
  end

  @doc """
  Flags a calendar integration for reconnection for a failure only its owner
  can resolve, such as a deleted booking calendar or credentials the provider
  now rejects, and discards the job with `discard_reason`, the
  operator-facing reason recorded on it. `cause` says which of those it was,
  for the count of reconnection flags.

  `message` is the explanation shown on the dashboard and in the owner's
  reconnection email, passed as its untranslated msgid (mark it with
  `dgettext_noop/2` in the `integrations_calendar` or
  `dashboard_integrations` domain) so the dashboard can translate it into
  the viewer's locale. Re-flagging an integration already awaiting
  reconnection sends no further email.
  """
  @spec flag_for_reconnection(
          CalendarIntegrationSchema.t(),
          String.t(),
          String.t(),
          Telemetry.reauth_cause()
        ) :: {:discard, String.t()} | {:error, String.t()}
  def flag_for_reconnection(
        %CalendarIntegrationSchema{} = integration,
        message,
        discard_reason,
        cause
      ) do
    case ReauthHandling.flag_and_notify(:calendar, integration, message, cause) do
      {:ok, _updated} -> {:discard, discard_reason}
      {:error, :not_found} -> {:discard, @gone}
      {:error, :notification_failed} -> {:error, "Failed to flag integration: #{discard_reason}"}
    end
  end

  defp kind(%CalendarIntegrationSchema{}), do: :calendar
  defp kind(%VideoIntegrationSchema{}), do: :video
end
