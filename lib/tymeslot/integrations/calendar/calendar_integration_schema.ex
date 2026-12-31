defmodule Tymeslot.Integrations.Calendar.CalendarIntegrationSchema do
  @moduledoc """
  Schema for calendar integrations.

  Supports multiple calendar providers:
  - CalDAV: Generic CalDAV servers (SabreDAV, Baikal, etc.)
  - Radicale: Lightweight CalDAV server with simple paths
  - Nextcloud: Nextcloud/ownCloud with remote.php/dav endpoint
  - Google: Google Calendar with OAuth
  - Outlook: Microsoft Outlook Calendar with OAuth
  - ICS subscription: a published iCalendar feed, read-only

  A subscription's feed URL lives in `subscription_url_encrypted`, not in
  `base_url`, because for this provider the URL *is* the credential: Google's
  "secret address in iCal format" and Outlook's published link grant anyone
  holding them full read access to the calendar. `base_url` carries only the
  feed's origin, which is what the dashboard renders.
  """
  use Ecto.Schema
  use Gettext, backend: TymeslotWeb.Gettext

  import Ecto.Changeset
  alias Tymeslot.ChangesetValidators.URL, as: URLValidator
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.DelegatedMailboxes
  alias Tymeslot.Integrations.Calendar.EventColour
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.RemovedCalendar
  alias Tymeslot.Integrations.Calendar.Shared.PathUtils
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Security.EncryptedString
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Security.SsrfGuard

  # The partial unique index allowing one active integration per user,
  # provider and account key.
  @account_index :unique_active_calendar_account_per_user

  @type t :: %__MODULE__{
          id: integer() | nil,
          user_id: integer() | nil,
          name: String.t() | nil,
          colour: String.t() | nil,
          provider: String.t(),
          base_url: String.t() | nil,
          username_encrypted: binary() | nil,
          password_encrypted: binary() | nil,
          access_token_encrypted: binary() | nil,
          refresh_token_encrypted: binary() | nil,
          subscription_url_encrypted: binary() | nil,
          token_expires_at: DateTime.t() | nil,
          oauth_scope: String.t() | nil,
          calendar_paths: [String.t()],
          calendar_list: [CalendarEntry.t()],
          removed_calendars: [RemovedCalendar.t()],
          default_booking_calendar_id: String.t() | nil,
          verify_ssl: boolean(),
          is_active: boolean(),
          paused_by_system_at: DateTime.t() | nil,
          switched_on_at: DateTime.t() | nil,
          all_events_busy: boolean(),
          use_for_contacts: boolean(),
          redirect_port_rule_exempt: boolean(),
          needs_reauth: boolean(),
          reauth_flagged_at: DateTime.t() | nil,
          reauth_cause: Telemetry.reauth_cause() | nil,
          writes_refused_at: DateTime.t() | nil,
          writes_refused_calendar_id: String.t() | nil,
          reads_refused_calendar_id: String.t() | nil,
          reads_refused_told_at: DateTime.t() | nil,
          provider_account_id: String.t() | nil,
          provider_account_email: String.t() | nil,
          provider_tenant_id: String.t() | nil,
          sync_error: String.t() | nil,
          google_channel_id: String.t() | nil,
          google_channel_resource_id: String.t() | nil,
          google_channel_expires_at: DateTime.t() | nil,
          google_channel_secret: String.t() | nil,
          google_sync_token: String.t() | nil,
          last_google_notification_at: DateTime.t() | nil,
          graph_subscription_id: String.t() | nil,
          graph_subscription_expires_at: DateTime.t() | nil,
          graph_client_state: String.t() | nil,
          graph_delta_link: String.t() | nil,
          last_outlook_notification_at: DateTime.t() | nil,
          push_channel_registered_at: DateTime.t() | nil,
          unannounced_change_seen_at: DateTime.t() | nil,
          caldav_sync_tier: integer() | nil,
          caldav_sync_tokens: %{optional(String.t()) => String.t()} | nil,
          caldav_sync_timezone: String.t() | nil,
          exchange_sync_states: %{optional(String.t()) => String.t()},
          items_unlisted_at: DateTime.t() | nil,
          unread_events: %{optional(String.t()) => String.t()} | nil,
          suspicious_listings: %{optional(String.t()) => String.t()} | nil,
          last_external_sync_at: DateTime.t() | nil,
          last_full_sync_at: DateTime.t() | nil,
          user: Tymeslot.Auth.UserSchema.t() | Ecto.Association.NotLoaded.t(),
          calendar_events:
            [Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema.t()]
            | Ecto.Association.NotLoaded.t(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "calendar_integrations" do
    field(:name, :string)
    field(:colour, :string)
    field(:provider, :string, default: "caldav")
    field(:base_url, :string)
    field(:username_encrypted, :binary)
    field(:password_encrypted, :binary)
    field(:access_token_encrypted, :binary)
    field(:refresh_token_encrypted, :binary)
    field(:subscription_url_encrypted, :binary)
    field(:token_expires_at, :utc_datetime)
    field(:oauth_scope, :string)
    field(:calendar_paths, {:array, :string}, default: [])
    field(:calendar_list, {:array, CalendarEntry}, default: [])
    # Calendars the server stopped listing, until the owner dismisses the
    # notice. Written only by `RemovedCalendars`, never cast from a form.
    embeds_many(:removed_calendars, RemovedCalendar, on_replace: :delete)
    field(:default_booking_calendar_id, :string)
    # Stored and threaded through the provider config maps, but no transport
    # reads it yet: no CalDAV request builds a TLS option from it, so
    # certificates are always verified whatever this says. That direction fails
    # closed, and no UI writes the column. It is reserved for the Exchange (EWS)
    # provider, whose client turns `false` into `verify: :verify_none` for the
    # self-signed certificates on-premises deployments carry. Not dead: do not
    # drop the column on the apparent grounds that nothing reads it.
    field(:verify_ssl, :boolean, default: true)
    field(:is_active, :boolean, default: true)
    # When the system gave up on reading this calendar, until its owner
    # reconnects it or switches it off; see `SystemPause`. The row stays
    # active meanwhile. Never cast.
    field(:paused_by_system_at, :utc_datetime)
    # When the owner last switched the calendar back on; nil for one never
    # switched off. Its cached events may date from before
    # (`Sync.refuse_empty_over_populated/4`). Never cast.
    field(:switched_on_at, :utc_datetime_usec)
    # A subscription (`ics_url`) whose events all block availability, even
    # those its feed marks free: holiday feeds mark every event that way. Read
    # by `Ics.Provider.list_events/2` and by `FreeBusy`, which reads the event
    # cache directly; no other provider honours it.
    field(:all_events_busy, :boolean, default: false)
    # Whether this connection's address books suggest contacts wherever the
    # owner types in whom to invite (`Tymeslot.Contacts`). CalDAV family
    # only; read over CardDAV from the same server.
    field(:use_for_contacts, :boolean, default: false)
    # A subscription saved before its feed's redirects were held to the port
    # rule, which `Ics.Feed` therefore follows to any port; the private
    # address checks still apply. Set only by the migration that introduced
    # it and never cast: a new subscription is held to the rule.
    field(:redirect_port_rule_exempt, :boolean, default: false)
    field(:needs_reauth, :boolean, default: false)
    # When `needs_reauth` last went from false to true. Deliberately left in
    # place when the flag clears, so a flag raised and resolved within the
    # hour still counts towards the rate `HealthCheck.Alerting` watches.
    field(:reauth_flagged_at, :utc_datetime)

    # Why it is flagged, the values of `t:Telemetry.reauth_cause/0`; nil while
    # it is not, and for an integration flagged before causes were recorded
    # until it is next flagged. Written by the flagging queries and never cast.
    field(:reauth_cause, Ecto.Enum,
      values: [
        :credentials_undecryptable,
        :expired_grant,
        :rejected_credentials,
        :refused_api_key,
        :rejected_subscription_url,
        :calendar_gone,
        :calendar_refused,
        :calendar_disabled,
        :no_calendar,
        :no_mailbox,
        :missing_scope,
        :write_unauthorized,
        :other
      ]
    )

    # When Google or Outlook last refused a booking as unauthorised; nil once
    # the owner has reconnected or moved bookings off the calendar below
    # (`WriteRefusal`). Written by the flagging queries and never cast.
    field(:writes_refused_at, :utc_datetime)
    # The calendar that refused it, among those the integration lists; nil
    # while none has, and for a refusal recorded without one.
    field(:writes_refused_calendar_id, :string)
    # The calendar whose CalDAV server refused to let the last sync that asked
    # read it, while it blocks times (`ReadRefusal`, which alone writes it);
    # nil while there is none.
    field(:reads_refused_calendar_id, :string)
    # When its host was emailed about that refusal; nil until they are.
    field(:reads_refused_told_at, :utc_datetime)

    field(:provider_account_id, :string)
    field(:provider_account_email, :string)
    # The Microsoft tenant of an Outlook account (the id token's `tid`); nil
    # for every other provider, and for an Outlook integration not connected
    # since it was recorded.
    field(:provider_tenant_id, :string)
    # Other people's mailboxes an Exchange login can open, lower-cased and
    # without repeats; see `DelegatedMailboxes`. Empty for every other provider.
    field(:delegated_mailboxes, {:array, :string}, default: [])
    field(:sync_error, :string)

    # Google webhook channel fields
    field(:google_channel_id, :string)
    field(:google_channel_resource_id, :string)
    field(:google_channel_expires_at, :utc_datetime)
    # The token inbound Google notifications are verified against, so holding
    # it is enough to forge a sync callback: encrypted at rest, and redacted
    # because Google and Outlook hand this whole struct to the availability
    # fan-out as the provider client, where anything that inspects a client
    # (an OTP crash report included) would print it.
    field(:google_channel_secret, EncryptedString,
      source: :google_channel_secret_encrypted,
      redact: true
    )

    field(:google_sync_token, :string)
    field(:last_google_notification_at, :utc_datetime)

    # Outlook subscription fields
    field(:graph_subscription_id, :string)
    field(:graph_subscription_expires_at, :utc_datetime)
    # The Outlook counterpart of `google_channel_secret`, kept the same way.
    # It is encrypted rather than hashed because renewing a subscription sends
    # it back to Graph.
    field(:graph_client_state, EncryptedString,
      source: :graph_client_state_encrypted,
      redact: true
    )

    # The delta link of the default calendar's feed. Every other calendar the
    # integration caches has its own feed, keyed by calendar id in
    # `graph_calendar_feeds` (see `Outlook.CalendarFeed`); a null column reads
    # as no such feed yet.
    field(:graph_delta_link, :string)
    field(:graph_calendar_feeds, :map, default: %{})
    field(:last_outlook_notification_at, :utc_datetime)

    # When the stored Google channel or Outlook subscription was created, which
    # renewing a subscription does not move; nil for one stored before this was
    # recorded.
    field(:push_channel_registered_at, :utc_datetime)

    # When a sync first found a change that the Google channel or Outlook
    # subscription had not announced; nil while it announces them
    # (`PushSilence`).
    field(:unannounced_change_seen_at, :utc_datetime)

    # CalDAV sync fields
    field(:caldav_sync_tier, :integer)
    # Keyed by calendar path, because a `DAV:sync-token` (Tier 1) and a
    # `getctag` (Tier 2) both describe one collection: a multi-calendar
    # integration keeps one per path, or every calendar but one would be
    # fetched in full every cycle.
    field(:caldav_sync_tokens, :map, default: %{})
    # The owner's timezone the tokens' events were read in; see
    # `CalDAV.Sync.State.follow_timezone/2`.
    field(:caldav_sync_timezone, :string)

    # Exchange (EWS) sync fields. A map rather than a single token because
    # `SyncFolderItems` is folder-scoped: an Exchange mailbox syncs each
    # selected calendar folder separately and each keeps its own state, where
    # Google and Graph hand out one token per account. Keyed by folder id, with
    # the mailbox's default calendar under `"calendar"`.
    field(:exchange_sync_states, :map, default: %{})

    # When the last full read of an Exchange mailbox's items met a day the
    # server would not list in full; nil once one has listed them all.
    field(:items_unlisted_at, :utc_datetime)

    # The calendars whose last sync met events it could not read, each with the
    # title of one of them (`Tymeslot.Integrations.Calendar.UnreadEvents`).
    field(:unread_events, :map)

    # The CalDAV calendars whose last listing left out too much to be believed,
    # by path, each with the time of the first such listing in a row
    # (`Tymeslot.Integrations.Calendar.CalDAV.SuspiciousListingQueries`).
    field(:suspicious_listings, :map)

    # Integration sync health
    field(:last_external_sync_at, :utc_datetime)
    field(:last_full_sync_at, :utc_datetime)

    # Virtual fields for decrypted values
    field(:username, :string, virtual: true, redact: true)
    field(:password, :string, virtual: true, redact: true)
    field(:access_token, :string, virtual: true, redact: true)
    field(:refresh_token, :string, virtual: true, redact: true)
    field(:subscription_url, :string, virtual: true, redact: true)

    belongs_to(:user, Tymeslot.Auth.UserSchema)

    has_many(:calendar_events, Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema,
      foreign_key: :calendar_integration_id
    )

    timestamps(type: :utc_datetime)
  end

  @doc """
  The name of the unique index on active integrations' account keys, as a
  refused write reports it.
  """
  @spec account_index() :: String.t()
  def account_index, do: Atom.to_string(@account_index)

  @doc """
  Answers whether `attrs` would build a valid row, without writing one.

  The creation paths that probe a user-supplied server run this before the
  probe. That probe is an outbound request to an address someone typed, and is
  metered as such, so a submission the changeset was always going to reject has
  to be refused ahead of it rather than after: the alternative charges an
  organiser's connection budget for a mistake decided entirely in-process.

  The changeset handed back is the one the insert would have returned, so
  callers render it unchanged.
  """
  @spec validate_new(map()) :: :ok | {:error, Ecto.Changeset.t()}
  def validate_new(attrs) do
    case %__MODULE__{} |> changeset(attrs) |> apply_action(:insert) do
      {:ok, _integration} -> :ok
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc """
  Whether the integration is a Google calendar awaiting reconnection because
  its grant is gone. Nothing asks Google about one again
  (`CalendarIntegrationQueries.without_expired_google_grants/1`), so nothing
  but its owner can end it, and they are reminded once.
  """
  @spec expired_google_grant?(map()) :: boolean()
  def expired_google_grant?(%{
        provider: "google",
        needs_reauth: true,
        reauth_cause: :expired_grant
      }),
      do: true

  def expired_google_grant?(_integration), do: false

  @doc false
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(calendar_integration, attrs) do
    calendar_integration
    |> cast(attrs, [
      :name,
      :colour,
      :provider,
      :base_url,
      :username,
      :password,
      :access_token,
      :refresh_token,
      :subscription_url,
      :token_expires_at,
      :oauth_scope,
      :calendar_paths,
      :calendar_list,
      :default_booking_calendar_id,
      :verify_ssl,
      :is_active,
      :all_events_busy,
      :use_for_contacts,
      :provider_account_id,
      :provider_account_email,
      :provider_tenant_id,
      :delegated_mailboxes,
      :user_id,
      :sync_error
    ])
    |> update_change(:delegated_mailboxes, &DelegatedMailboxes.normalise/1)
    |> update_change(:base_url, &PathUtils.normalize_base_url/1)
    |> prune_unsynced_caldav_paths()
    |> restart_google_sync()
    |> restart_outlook_sync()
    |> validate_required([:name, :provider, :user_id])
    # The column is a varchar(255); provider-supplied names (an Outlook mailbox,
    # a CalDAV collection title) are not length-checked anywhere upstream, so
    # without this an overlong one reaches Postgres and raises rather than
    # returning an invalid changeset. Names a person types are held to the
    # tighter `InputValidators.validate_integration_name/2` range at the form
    # boundary; this is the floor under every path.
    |> validate_length(:name, max: 255)
    # The same floor for the server address, which the forms do not limit.
    |> validate_length(:base_url, max: 255, count: :codepoints)
    |> validate_account_id_length()
    |> validate_base_url_for_caldav()
    |> validate_delegated_mailboxes()
    |> validate_inclusion(
      :provider,
      ProviderConfig.provider_constraint_list()
    )
    # Only a palette key or nothing. `validate_inclusion/3` skips nil changes,
    # so clearing the colour back to the automatic rotation passes untouched,
    # and `cast/3` has already turned "" into nil.
    |> validate_inclusion(:colour, EventColour.keys(),
      message: dgettext_noop("errors", "is not a valid colour")
    )
    |> URLValidator.validate_url(:base_url,
      block_private_ips: not SsrfGuard.allow_private_for_calendar?()
    )
    |> URLValidator.validate_port(:base_url,
      allow_private: SsrfGuard.allow_private_for_calendar?()
    )
    |> encrypt_credentials()
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:provider, name: :calendar_integrations_provider_check)
    |> unique_constraint([:user_id, :provider, :provider_account_id],
      name: @account_index,
      # `TymeslotWeb.Components.CoreComponents.Forms.translate_error/1` runs the stored msgid
      # through the "errors" domain at render time, so the changeset must
      # carry the untranslated msgid — hence `dgettext_noop/2`, not
      # `dgettext/2`, which would translate here and miss the lookup there.
      message: dgettext_noop("errors", "an integration for this account already exists")
    )
    |> unique_constraint([:user_id, :provider],
      name: :unique_active_calendar_null_account_per_user,
      message: dgettext_noop("errors", "an integration for this provider already exists")
    )
  end

  # Google issues a sync token and a push channel for one calendar, the one
  # bookings go to, so neither outlives a change of it, nor the first record of
  # the account, which may be another than the one they came from. Without its
  # token the next sync reads the calendar in full. The channel still runs at
  # Google and has to be stopped there, so it stays on record, but counts as
  # expired: `PushSilence` expects nothing more of it, and
  # `Tymeslot.Workers.RenewWebhookChannelsWorker` replaces it. No other
  # provider's integration has either.
  defp restart_google_sync(%{changes: %{default_booking_calendar_id: _moved}} = changeset),
    do: forget_google_sync(changeset)

  defp restart_google_sync(
         %{data: %{provider_account_id: nil}, changes: %{provider_account_id: _recorded}} =
           changeset
       ),
       do: forget_google_sync(changeset)

  defp restart_google_sync(changeset), do: changeset

  defp forget_google_sync(changeset) do
    changeset = put_change(changeset, :google_sync_token, nil)

    if get_field(changeset, :google_channel_id),
      do: put_change(changeset, :google_channel_expires_at, DateTime.utc_now(:second)),
      else: changeset
  end

  # The first record of the account may be another than the one Graph issued the
  # subscription and the delta links for. Without its id the notifications the
  # subscription goes on sending, until it expires within two days, match no
  # integration, and the next sync reads the account in full and registers a
  # subscription there. Forced, because one may have been stored since the
  # integration was read. No other provider's integration has any of them.
  defp restart_outlook_sync(
         %{data: %{provider_account_id: nil}, changes: %{provider_account_id: _recorded}} =
           changeset
       ) do
    Enum.reduce(
      [
        graph_subscription_id: nil,
        graph_client_state: nil,
        graph_subscription_expires_at: nil,
        graph_delta_link: nil,
        graph_calendar_feeds: %{}
      ],
      changeset,
      fn {field, value}, changeset -> force_change(changeset, field, value) end
    )
  end

  defp restart_outlook_sync(changeset), do: changeset

  # Checked whenever the list, the provider or the account address changes, so
  # moving either of the latter cannot leave a list that now breaks a rule.
  defp validate_delegated_mailboxes(changeset) do
    mailboxes = get_field(changeset, :delegated_mailboxes) || []

    if mailboxes != [] and
         Enum.any?(
           [:delegated_mailboxes, :provider, :provider_account_email],
           &Map.has_key?(changeset.changes, &1)
         ) do
      changeset
      |> reject_delegated_mailboxes_off_exchange()
      |> reject_malformed_delegated_mailboxes(mailboxes)
      |> reject_own_delegated_mailbox(mailboxes)
    else
      changeset
    end
  end

  defp reject_delegated_mailboxes_off_exchange(changeset) do
    if get_field(changeset, :provider) == "exchange" do
      changeset
    else
      add_error(
        changeset,
        :delegated_mailboxes,
        dgettext_noop("errors", "can only be set on an Exchange integration")
      )
    end
  end

  defp reject_malformed_delegated_mailboxes(changeset, mailboxes) do
    case DelegatedMailboxes.validate(mailboxes) do
      {:ok, _mailboxes} ->
        changeset

      {:error, :too_many} ->
        # A counted message: `ChangesetErrors.translate/1` looks it up as a
        # plural, so it is registered with `dngettext_noop/3` in
        # `TymeslotWeb.Gettext.EctoErrorMsgids`, not here.
        add_error(
          changeset,
          :delegated_mailboxes,
          "can list at most %{count} mailboxes",
          count: DelegatedMailboxes.max_mailboxes()
        )

      {:error, {:invalid_address, address}} ->
        add_error(
          changeset,
          :delegated_mailboxes,
          dgettext_noop("errors", "%{address} is not a valid mailbox address"),
          address: address
        )
    end
  end

  # The login's own mailbox is already read; listing it again would show its
  # calendars twice.
  defp reject_own_delegated_mailbox(changeset, mailboxes) do
    own =
      changeset
      |> get_field(:provider_account_email)
      |> to_string()
      |> String.trim()
      |> String.downcase()

    if own != "" and own in mailboxes do
      add_error(changeset, :delegated_mailboxes, dgettext_noop("errors", "is your own mailbox"))
    else
      changeset
    end
  end

  # A path's sync token only describes that path while it is synced. Kept after
  # the owner deselects a calendar, it would resume a later reselection from a
  # delta that assumes the cache already holds everything before it. Nor does a
  # suspicious listing from before the gap say anything of one after it.
  defp prune_unsynced_caldav_paths(changeset) do
    case fetch_change(changeset, :calendar_paths) do
      {:ok, paths} ->
        Enum.reduce(
          [:caldav_sync_tokens, :suspicious_listings],
          changeset,
          &keep_paths(&2, &1, paths || [])
        )

      :error ->
        changeset
    end
  end

  defp keep_paths(changeset, field, paths) do
    case get_field(changeset, field) do
      %{} = by_path when map_size(by_path) > 0 ->
        put_change(changeset, field, Map.take(by_path, paths))

      _none ->
        changeset
    end
  end

  @doc """
  Changeset for flipping `is_active`, which ends a pause by the system
  (`SystemPause`) either way, and records when the calendar was switched on.

  Carries the same uniqueness declarations as `changeset/2`, because both
  partial indexes are predicated on `is_active = true`: reactivating a row moves
  it *into* the index and genuinely contends. A bare `Ecto.Changeset.change/2`
  declares none of them, so a violation raises `Ecto.ConstraintError` instead of
  returning an invalid changeset the caller can render.
  """
  @spec activation_changeset(t(), boolean()) :: Ecto.Changeset.t()
  def activation_changeset(%__MODULE__{} = integration, is_active) do
    integration
    |> change(%{is_active: is_active, paused_by_system_at: nil})
    |> stamp_switched_on(is_active)
    |> unique_constraint([:user_id, :provider, :provider_account_id],
      name: @account_index,
      message: dgettext_noop("errors", "an integration for this account already exists")
    )
    |> unique_constraint([:user_id, :provider],
      name: :unique_active_calendar_null_account_per_user,
      message: dgettext_noop("errors", "an integration for this provider already exists")
    )
  end

  defp stamp_switched_on(changeset, true),
    do: put_change(changeset, :switched_on_at, Clock.utc_now())

  defp stamp_switched_on(changeset, false), do: changeset

  @doc """
  Changeset for the state the application itself records on an integration:
  the push channel or Graph subscription, sync tokens and timestamps. `attrs`
  are trusted and applied without `changeset/2`'s validation.
  """
  @spec bookkeeping_changeset(t(), map()) :: Ecto.Changeset.t()
  def bookkeeping_changeset(%__MODULE__{} = integration, attrs) when is_map(attrs) do
    change(integration, attrs)
  end

  # Read at runtime rather than bound into a module attribute: the list is only
  # ever used inside this function body, never in a guard, so compile-time
  # binding buys nothing and costs a compile-time dependency on
  # `ProviderConfig` — one of the edges `mix xref --label compile-connected`
  # caps.
  defp validate_base_url_for_caldav(changeset) do
    provider = get_field(changeset, :provider)

    if provider in ProviderConfig.caldav_based_provider_strings() do
      validate_required(changeset, [:base_url])
    else
      changeset
    end
  end

  # The "||" between the two parts of the account key.
  @account_id_separator_length 2

  # A connection made with a login is keyed on its address and username joined
  # together, in a varchar(255) of its own that two values within their limits
  # can still overflow. The longer of the two is the one to shorten, to what the
  # other leaves room for, or to half the room when both are over that.
  defp validate_account_id_length(%{errors: errors} = changeset) do
    validate_change(changeset, :provider_account_id, fn :provider_account_id, account_id ->
      length = codepoint_count(account_id)

      if length > 255 and not Keyword.has_key?(errors, :base_url),
        do: [too_long_part(changeset, length)],
        else: []
    end)
  end

  # The address joined is the one entered, which `base_url` may hold a shorter
  # form of, so its length is what the username leaves of the whole.
  defp too_long_part(changeset, account_id_length) do
    room = 255 - @account_id_separator_length
    username = codepoint_count(get_field(changeset, :username) || "")
    address = account_id_length - @account_id_separator_length - username

    {field, other} =
      if address >= username, do: {:base_url, username}, else: {:username, address}

    # Worded as `validate_length/3` words it, so it shares that translation.
    {field,
     {"should be at most %{count} character(s)",
      count: max(room - other, div(room, 2)), validation: :length, kind: :max, type: :string}}
  end

  defp codepoint_count(text), do: text |> String.codepoints() |> length()

  @doc """
  Decrypts the username and password fields.
  Also decrypts OAuth tokens and a subscription feed URL if present.
  """
  @spec decrypt_credentials(t()) :: t()
  def decrypt_credentials(%__MODULE__{} = integration) do
    %{
      integration
      | username: Encryption.decrypt(integration.username_encrypted),
        password: Encryption.decrypt(integration.password_encrypted),
        access_token: Encryption.decrypt(integration.access_token_encrypted),
        refresh_token: Encryption.decrypt(integration.refresh_token_encrypted),
        subscription_url: Encryption.decrypt(integration.subscription_url_encrypted)
    }
  end

  @doc """
  Converts a persisted integration into the plain, atom-keyed config map that
  the CalDAV-family `Provider.perform_connection_test/1` callbacks read.

  The struct itself cannot be passed: those callbacks read their config with
  bracket access, which structs do not support. A plain map supports both
  bracket and dot access, so this is the one shape every CalDAV-family
  provider callback can consume. This is `Calendar.Connection.probe/3`'s only
  caller of `to_provider_config/1`, and that path deliberately never calls
  `validate_config/1` (see its moduledoc), so only what `perform_connection_test/1`
  itself reads across all seven CalDAV-family providers needs to survive the
  conversion: `:base_url`, `:username`, `:password`, `:calendar_paths`, and
  `:provider`.

  Unlike `Map.from_struct/1`, this never carries the `*_encrypted` ciphertext
  fields or any other schema field across, so a crash report generated while
  handling the resulting map can't print more than a CalDAV connection test
  ever needed.

  Callers must decrypt credentials first (see `decrypt_credentials/1`); this
  function does not decrypt.
  """
  @spec to_provider_config(t()) :: map()
  def to_provider_config(%__MODULE__{} = integration) do
    %{
      base_url: integration.base_url,
      username: integration.username,
      password: integration.password,
      calendar_paths: integration.calendar_paths || [],
      provider: integration.provider
    }
  end

  @doc """
  Decrypts the OAuth token fields.
  """
  @spec decrypt_oauth_tokens(t()) :: t()
  def decrypt_oauth_tokens(%__MODULE__{} = integration) do
    %{
      integration
      | access_token: Encryption.decrypt(integration.access_token_encrypted),
        refresh_token: Encryption.decrypt(integration.refresh_token_encrypted)
    }
  end

  @encrypted_credential_fields [
    :username_encrypted,
    :password_encrypted,
    :access_token_encrypted,
    :refresh_token_encrypted,
    :subscription_url_encrypted
  ]

  # The virtual counterparts callers actually write. Derived from the encrypted
  # list so the two cannot drift: `attrs` carry `:password`, never
  # `:password_encrypted`, which only exists after `encrypt_credentials/1` runs.
  @credential_fields Enum.map(@encrypted_credential_fields, fn field ->
                       field
                       |> Atom.to_string()
                       |> String.replace_suffix("_encrypted", "")
                       |> String.to_atom()
                     end)

  @doc """
  Returns the list of encrypted credential field atoms on this schema. Used by
  `decryption_status/1` so the authoritative list lives in one place.
  """
  @spec encrypted_credential_fields() :: [atom()]
  def encrypted_credential_fields, do: @encrypted_credential_fields

  @doc """
  Returns the virtual credential field atoms a caller supplies in `attrs`.

  Use this when deciding whether an update carries credentials the owner just
  supplied; the encrypted names never appear in caller-supplied attrs.
  """
  @spec credential_fields() :: [atom()]
  def credential_fields, do: @credential_fields

  @doc """
  Reports whether any encrypted credential on the integration fails to decrypt
  under the current keyring. Returns `:ok` when every ciphertext is either
  absent or decryptable, `:requires_reencryption` otherwise.

  Used by sync workers to short-circuit jobs when no configured key opens a
  credential: a data key removed from `DATA_ENCRYPTION_KEYS` while values
  remained under it, `LEGACY_KEY_RETIRED` set too early, or `SECRET_KEY_BASE`
  changed while values were still on the legacy key. The worker can then flag
  `needs_reauth` so the user sees a reconnect prompt.
  """
  @spec decryption_status(t()) :: :ok | :requires_reencryption
  def decryption_status(%__MODULE__{} = integration) do
    encrypted_values = Enum.map(@encrypted_credential_fields, &Map.get(integration, &1))

    if Enum.any?(
         encrypted_values,
         &(Encryption.decrypt_with_status(&1) == {:error, :requires_reencryption})
       ) do
      :requires_reencryption
    else
      :ok
    end
  end

  # Private functions

  defp encrypt_credentials(changeset) do
    changeset
    |> encrypt_field(:username, :username_encrypted)
    |> encrypt_field(:password, :password_encrypted)
    |> encrypt_field(:access_token, :access_token_encrypted)
    |> encrypt_field(:refresh_token, :refresh_token_encrypted)
    |> encrypt_field(:subscription_url, :subscription_url_encrypted)
  end

  defp encrypt_field(changeset, virtual_field, encrypted_field) do
    case get_change(changeset, virtual_field) do
      nil ->
        changeset

      value ->
        changeset
        |> put_change(encrypted_field, Encryption.encrypt(value))
        |> delete_change(virtual_field)
    end
  end
end
