defmodule Tymeslot.Integrations.Shared.ReauthHandling do
  @moduledoc """
  Shared handler for the paths that end in "the user has to reconnect".

  One use is the "credentials no longer decrypt" path: when a
  query module returns `{:error, :requires_reencryption, integration}`, callers
  delegate here to log a warning, flag the integration for reauthentication,
  and return a normalised result. Permanent OAuth failures (an expired or
  revoked grant, credentials the provider now rejects) share the same
  side-effects but not the same diagnosis, so the reason is carried explicitly
  as a `t:cause/0`.

  `flag/3` and `flag_and_notify/4` return plain results, for callers that
  want the side-effect and a success/failure signal. Oban jobs translate them
  into `{:discard, _} | {:error, _}` through `Tymeslot.Workers.ReauthOutcome`.

  Nothing here may read the calendar or video context: both are built on
  this module, and the code below them flags through it.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AppEnv
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.BreakerOutcome
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Shared.IntegrationTypes
  alias Tymeslot.Integrations.Shared.StoredReason
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption

  require Logger

  @typedoc """
  Why the integration needs reconnecting.

  * `:credentials_undecryptable` — the stored ciphertext no longer decrypts
    under the current encryption key.
  * `:expired_grant` — the OAuth grant has expired or the user revoked it.
  * `:rejected_credentials` — the provider rejected the credentials for some
    other permanent reason (`access_denied`, a bare 401).
  * `:refused_api_key`: the provider's server refused the API key the
    integration was saved with (`{:invalid_api_key, _}`), which a new key
    fixes, not a reconnection.
  * `:rejected_subscription_url` — a published calendar feed rejected the
    stored subscription link (401/403), which means it was revoked or
    rotated rather than that any credentials expired.
  """
  @type cause ::
          :credentials_undecryptable
          | :expired_grant
          | :rejected_credentials
          | :refused_api_key
          | :rejected_subscription_url

  @default_cause :credentials_undecryptable

  # The OAuth error codes for a grant that is gone or waits for its owner.
  @expired_grant_codes ~w(invalid_grant interaction_required consent_required)

  @discard_reason "Credentials require reauthentication"
  @default_password_rejection_threshold 3

  @key_missing_discard_reason "Credentials are encrypted under a key missing from the keyring"

  # One row per cause: the operator-facing log line and the message persisted
  # to the integration's `sync_error`, which the account owner reads. Keeping
  # them together stops the two from drifting, and stops a decryption
  # diagnosis being reused for an OAuth failure it does not describe.
  #
  # `message` is persisted as its English msgid, never translated here: the
  # flagging process's locale belongs to whoever happened to trigger the flag,
  # not to the owner who reads it. The dashboard translates it into the
  # viewer's locale when it renders (`ConnectionLabels.reconnect_reason/1`).
  @causes %{
    credentials_undecryptable: %{
      log: "Integration credentials cannot be decrypted — flagging for reauth",
      message:
        dgettext_noop(
          "dashboard_integrations",
          "Stored credentials could not be decrypted with the current encryption key. Please reconnect the integration."
        )
    },
    expired_grant: %{
      log: "Integration authorisation has expired or been revoked — flagging for reauth",
      message:
        dgettext_noop(
          "dashboard_integrations",
          "Access to the connected account has expired or been revoked. Please reconnect the integration."
        )
    },
    rejected_credentials: %{
      log: "Integration credentials were rejected by the provider — flagging for reauth",
      message:
        dgettext_noop(
          "dashboard_integrations",
          "The provider rejected the stored credentials for this integration. Please reconnect the integration."
        )
    },
    refused_api_key: %{
      log: "Integration API key was refused by the provider, flagging for reauth",
      message:
        dgettext_noop(
          "dashboard_integrations",
          "The server refused the API key. Edit this integration and enter a new API key."
        )
    },
    rejected_subscription_url: %{
      log: "Calendar subscription feed rejected the stored link — flagging for reauth",
      message:
        dgettext_noop(
          "dashboard_integrations",
          "The calendar feed rejected the stored link. It was probably revoked or reset — subscribe again with a fresh URL."
        )
    }
  }

  @doc """
  The error message recorded when flagging an integration for reauth for the
  given `t:cause/0`: the untranslated msgid, exactly as persisted to
  `sync_error`.

  Exposed so tests can pin the persisted message without restating the copy.
  """
  @spec reauth_error_message(cause()) :: String.t()
  def reauth_error_message(cause), do: fetch_cause(cause).message

  @doc """
  The reason an Oban job is discarded with once its integration has been
  flagged for reauthentication. Only the owner can fix that, so workers
  declare it an expected outcome (`Tymeslot.Infrastructure.ExpectedJobOutcome`).
  """
  @spec discard_reason() :: String.t()
  def discard_reason, do: @discard_reason

  @doc """
  How many consecutive credential rejections a password calendar (the CalDAV
  family and Exchange) must see before it is flagged for reconnection. Three by
  default; configurable via `:caldav_reauth_after_failed_cycles`, where `1`
  restores flagging on the first rejection.

  Such a server can answer a single request with a 401 it does not mean: a
  shared host under load or mid-maintenance briefly loses its authentication
  backend (for Exchange, a domain controller restarting), and every account on
  it gets one 401 at the same moment. A flag is
  costly to raise by mistake, because a flagged integration is neither synced
  nor probed back to health, so only its owner reconnecting clears it, and
  bookings are not written to it in the meantime. An OAuth grant that is
  refused is a different matter (the grant really is gone), so this does not
  apply to OAuth providers.

  Shared by the CalDAV and Exchange sync workers, which count consecutive
  rejected sync cycles some minutes apart
  (`Tymeslot.Workers.PasswordRejection`), and the health probe, which counts
  consecutive hard failures. A refused write of a booking neither flags such a
  calendar nor counts.
  """
  @spec password_rejection_threshold() :: pos_integer()
  def password_rejection_threshold do
    AppEnv.get_env(
      :tymeslot,
      :caldav_reauth_after_failed_cycles,
      @default_password_rejection_threshold
    )
  end

  @doc """
  The reason an Oban job is discarded with when its integration's credentials
  are under an encryption key missing from the keyring (see `flag/3`). Not an
  expected end: only the operator can fix it, by adding the key back.
  """
  @spec key_missing_discard_reason() :: String.t()
  def key_missing_discard_reason, do: @key_missing_discard_reason

  @doc """
  Which `t:cause/0` a permanent credential failure describes.

  `invalid_grant` and `:token_expired` mean the grant itself is gone: expired,
  or revoked by the user in their provider account. `interaction_required` and
  `consent_required` mean the same to its owner: the provider honours it again
  only once they have signed in anew. `{:invalid_api_key, _}` is
  a refused API key, which the owner replaces in the integration's settings.
  Anything else the provider refused counts as rejected credentials. Each
  gets its own message because each sends the owner somewhere different.

  A binary reason is matched on whole-word tokens, so the marker has to reach
  this function intact: a caller that replaces the provider's error text with
  its own wording loses the distinction.
  """
  @spec rejection_cause(term()) :: :expired_grant | :refused_api_key | :rejected_credentials
  def rejection_cause(:token_expired), do: :expired_grant
  def rejection_cause({:invalid_api_key, _message}), do: :refused_api_key

  def rejection_cause(reason) when is_binary(reason) do
    if Enum.any?(BreakerOutcome.error_tokens(reason), &(&1 in @expired_grant_codes)),
      do: :expired_grant,
      else: :rejected_credentials
  end

  def rejection_cause({:exception, message}) when is_binary(message),
    do: rejection_cause(message)

  def rejection_cause(_reason), do: :rejected_credentials

  @doc """
  Flags an integration of `kind` for reauthentication with the diagnosis of
  `cause` (a `t:cause/0`, `:credentials_undecryptable` by default), through
  `flag_and_notify/4`. Logs a warning when this is a new flag.

  Returns `{:error, :not_found}` when the integration's row is gone, and
  `{:error, :notification_failed}` when nothing was flagged because the email
  could not be queued.

  Credentials that do not decrypt because the key that wrote them is missing
  from the keyring (`Encryption.absent_key_version/1`) are the operator's
  mistake, and adding the key back recovers every one of them: the
  integration is not flagged and its owner not emailed. The failure is
  logged and reported to error tracking instead, and the answer is
  `{:error, :encryption_key_missing}`.
  """
  @spec flag(IntegrationTypes.kind(), struct(), cause()) ::
          :ok | {:error, :not_found | :notification_failed | :encryption_key_missing}
  def flag(kind, integration, cause \\ @default_cause) do
    cause_key = cause_key(cause)
    log_name = IntegrationTypes.log_name(kind)

    with :credentials_undecryptable <- cause_key,
         versions when versions != [] <- absent_key_versions(kind, integration) do
      report_key_missing(integration, log_name, versions)
      Telemetry.encryption_key_missing(kind, integration.provider)
      {:error, :encryption_key_missing}
    else
      _flaggable -> flag_cause(kind, integration, cause_key, log_name)
    end
  end

  defp flag_cause(kind, integration, cause_key, log_name) do
    %{log: log, message: message} = fetch_cause(cause_key)

    if cause_key == :credentials_undecryptable,
      do: report_undecryptable(integration, log_name)

    with {:ok, _updated, flag} <- raise_flag(kind, integration, message, cause_key) do
      if flag == :new_flag do
        Logger.warning(log,
          integration_type: log_name,
          provider: integration.provider,
          integration_id: integration.id,
          user_id: integration.user_id
        )
      end

      :ok
    end
  end

  @doc """
  Flags an integration of `kind` whose credentials do not decrypt, as
  `flag/3` does, for a caller answering its owner: returns the sentence that
  says so and asks them to reconnect, in the current locale. When the key is
  missing from the keyring, only the operator can put that right, so nothing
  is flagged and the sentence says there is no need to reconnect.
  """
  @spec flag_unreadable(IntegrationTypes.kind(), struct()) :: String.t()
  def flag_unreadable(kind, integration) do
    case flag(kind, integration, :credentials_undecryptable) do
      {:error, :encryption_key_missing} ->
        dgettext(
          "dashboard_integrations",
          "Tymeslot cannot use this connection at the moment because of a problem on the Tymeslot server. You do not need to reconnect it. Please try again later."
        )

      _flagged ->
        StoredReason.translate(reauth_error_message(:credentials_undecryptable))
    end
  end

  @doc """
  Marks an integration of `kind` `needs_reauth` with `message` (an untranslated
  msgid, see `t:cause/0`) as its sync error, and emails the owner when this
  is a new flag. The owner of a Google calendar whose grant is gone is also
  sent one reminder a week after the flag, if it is still flagged then,
  whichever flag diagnosed it: a sync may flag the calendar for refused
  credentials before a token refresh learns that the grant is gone.

  Only a false to true transition is news: re-flagging an integration the
  owner has already been told about would email them again about a problem
  they are already looking at. The transition is decided by the row, so of
  two flaggers holding the same stale struct only one sends the email.

  The flag and the email job commit together. Every later flag reads the row
  as already flagged, so a flag that committed without its email would leave
  the owner never told; if the job cannot be inserted, the flag is rolled
  back and `{:error, :notification_failed}` returned, for the caller to retry.

  A new flag is counted once it has committed, under the `t:cause/0` the
  caller diagnosed; a caller that passes none is counted as `:other`.
  """
  @spec flag_and_notify(
          IntegrationTypes.kind(),
          struct(),
          String.t(),
          Telemetry.reauth_cause()
        ) ::
          {:ok, struct()} | {:error, :not_found | :notification_failed}
  def flag_and_notify(kind, integration, message, cause \\ :other) do
    with {:ok, updated, _flag} <- raise_flag(kind, integration, message, cause),
         do: {:ok, updated}
  end

  @doc """
  `flag_and_notify/4` for a caller that has to know whether the owner was told:
  `:new_flag` when this raised the flag and queued the email,
  `:already_flagged` when the flag stood before and no email goes out.
  """
  @spec raise_flag(IntegrationTypes.kind(), struct(), String.t(), Telemetry.reauth_cause()) ::
          {:ok, struct(), :new_flag | :already_flagged}
          | {:error, :not_found | :notification_failed}
  def raise_flag(kind, integration, message, cause) do
    result =
      Repo.transaction(fn ->
        case IntegrationTypes.queries(kind).flag_needs_reauth(integration, message, cause) do
          {:ok, updated, true} -> {notify(kind, updated), :new_flag}
          {:ok, updated, false} -> {remind(kind, updated), :already_flagged}
          {:error, :not_found} -> Repo.rollback(:not_found)
        end
      end)

    case result do
      {:ok, {updated, flag}} ->
        if flag == :new_flag, do: Telemetry.reauth_required(kind, updated.provider, cause)
        {:ok, updated, flag}

      {:error, :not_found} = gone ->
        Logger.warning("Integration to flag for reauth no longer exists",
          integration_type: IntegrationTypes.log_name(kind),
          integration_id: integration.id
        )

        gone

      {:error, _reason} = failure ->
        failure
    end
  end

  # A uniqueness conflict is reported as :ok: an email for this flag is
  # already queued.
  defp notify(kind, updated) do
    owner = %{id: updated.user_id}

    case EmailScheduler.schedule_integration_reauth_notification(owner, updated, kind) do
      :ok -> remind(kind, updated)
      {:error, _reason} -> Repo.rollback(:notification_failed)
    end
  end

  defp remind(kind, updated) do
    case schedule_reminder(kind, %{id: updated.user_id}, updated) do
      :ok -> updated
      {:error, _reason} -> Repo.rollback(:notification_failed)
    end
  end

  defp schedule_reminder(:calendar, owner, updated) do
    if CalendarIntegrationSchema.expired_google_grant?(updated),
      do: EmailScheduler.schedule_integration_reauth_reminder(owner, updated, :calendar),
      else: :ok
  end

  defp schedule_reminder(:video, _owner, _updated), do: :ok

  defp cause_key(cause) when is_map_key(@causes, cause), do: cause
  defp cause_key(_unknown), do: @default_cause

  defp fetch_cause(cause), do: Map.fetch!(@causes, cause_key(cause))

  # Credentials that no longer decrypt usually mean the encryption key was
  # lost or rotated: the operator's to fix, and never one integration's
  # alone. The job that meets them is discarded as an expected end, since
  # only a reconnect recovers that integration, so the failure is recorded
  # here instead. One call site and one reason, so however many
  # integrations are affected it is one error, and one new-error alert.
  defp absent_key_versions(kind, integration) do
    IntegrationTypes.schema(kind).encrypted_credential_fields()
    |> Enum.flat_map(fn field ->
      case Encryption.absent_key_version(Map.get(integration, field)) do
        {:ok, version} -> [version]
        :error -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # An error, not a flag: the key report run at boot names the same ids with
  # their counts. Reported per integration from one call site, so however many
  # are affected it is one error in error tracking.
  defp report_key_missing(integration, log_name, versions) do
    ErrorTracking.report_error(:encryption_key_missing, nil, %{
      integration_type: log_name,
      provider: integration.provider,
      integration_id: integration.id,
      user_id: integration.user_id,
      missing_key_ids: versions
    })
  end

  defp report_undecryptable(integration, log_name) do
    ErrorTracking.report_error(:credentials_undecryptable, nil, %{
      integration_type: log_name,
      provider: integration.provider,
      integration_id: integration.id,
      user_id: integration.user_id
    })
  end
end
