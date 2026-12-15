defmodule Tymeslot.Integrations.Video.ProviderConfig do
  @moduledoc """
  Centralized configuration for video providers.

  This module is the single source of truth for what each provider is: its
  module (`@modules`), family, display name, dashboard metadata, credentials
  and room behaviour (`@specs`). It also supports switching providers off via
  config; the switch applies only where something new starts (`parse/1`,
  `all_providers/0`), never to a provider's existing integrations
  (`parse_known/1`, `get_provider/1`).
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Integrations.Shared.{ProviderConfigHelper, ProviderToggle}
  alias Tymeslot.Integrations.Shared.Providers.Families
  alias Tymeslot.Integrations.Video.Providers

  @providers [
    :mirotalk,
    :google_meet,
    :teams,
    :zoom,
    :kmeet,
    :jitsi,
    :nextcloud_talk,
    :whereby,
    :custom
  ]
  @dev_only_providers []

  @typedoc """
  The provider-specific changeset rules `VideoIntegrationSchema` applies:

    * `:required` — fields that must be present;
    * `:credential_pairs` — `{virtual_field, encrypted_field}` pairs where the
      virtual field is required only when the encrypted counterpart is absent;
    * `:url_fields` — addresses the organiser types, validated as URLs and
      refused a private address unless the operator allows them.
  """
  @type credential_spec :: %{
          required: [atom()],
          credential_pairs: [{atom(), atom()}],
          url_fields: [atom()]
        }

  # Compile-time lookup from the provider's string form to its atom, covering
  # every statically known provider regardless of runtime toggles. Parsing
  # through this table keeps the string entry points total: no
  # `String.to_existing_atom/1` raise to rescue, and no dependence on whether
  # the atom happens to have been loaded yet.
  @provider_atoms Map.new(@providers ++ @dev_only_providers, &{Atom.to_string(&1), &1})

  # Each provider's `Tymeslot.Integrations.Video.Providers.ProviderBehaviour`
  # implementation, kept out of `@specs`: the lists below are worked out from
  # `@specs` while this module compiles, and a module named there would make
  # every provider a compile-time dependency of this one.
  @modules %{
    mirotalk: Providers.MiroTalkProvider,
    google_meet: Providers.GoogleMeetProvider,
    teams: Providers.TeamsProvider,
    zoom: Providers.ZoomProvider,
    kmeet: Providers.KmeetProvider,
    jitsi: Providers.JitsiProvider,
    nextcloud_talk: Providers.NextcloudTalkProvider,
    whereby: Providers.WherebyProvider,
    custom: Providers.CustomProvider
  }

  # Nothing the user must give: the provider has a fixed host.
  @no_credentials %{required: [], credential_pairs: [], url_fields: []}

  # An access token and its refresh token, and nothing else.
  @oauth_credentials %{
    required: [],
    credential_pairs: [
      access_token: :access_token_encrypted,
      refresh_token: :refresh_token_encrypted
    ],
    url_fields: []
  }

  # Everything known about each provider, the one place to add one (with its
  # module above):
  #
  #   * `family` — how it connects, in the shared vocabulary of
  #     `Tymeslot.Integrations.Shared.Providers.Families`;
  #   * `display_name`, `icon`, `description`, `button_text`, `click_event` —
  #     what the dashboard shows;
  #   * `circuit_breaker_enabled` — whether its calls run behind a breaker;
  #   * `probe_on_create` — whether connecting it proves the credentials
  #     against the organiser's server first (a metered connection test);
  #   * `rooms` — what its rooms are like:
  #       - `:deleted_after_meeting`: the room persists on the organiser's own
  #         server or account until something deletes it, so Tymeslot deletes
  #         it some days after its meeting ends;
  #       - `:held_as_calendar_event`: the room is an event of its own in the
  #         organiser's calendar holding the meeting's title, start and end (a
  #         Teams meeting not attached to its event), so it has to move and go
  #         with its event, and only a record of it can find it again;
  #       - `:updated_on_reschedule`: the room holds the meeting's time or
  #         name on the provider's side, so a reschedule is sent to it;
  #   * `credentials` — what an integration with it must hold
  #     (`t:credential_spec/0`).
  @specs %{
    mirotalk: %{
      probe_on_create: true,
      family: :other,
      display_name: "MiroTalk P2P",
      credentials: %{
        required: [:base_url],
        credential_pairs: [api_key: :api_key_encrypted],
        url_fields: [:base_url]
      },
      rooms: [],
      icon: "mirotalk",
      description: dgettext_noop("integrations_video", "Self-hosted peer-to-peer video meetings"),
      button_text: "Connect MiroTalk",
      click_event: "connect_mirotalk",
      circuit_breaker_enabled: true
    },
    google_meet: %{
      family: :oauth,
      display_name: "Google Meet",
      credentials: @oauth_credentials,
      rooms: [],
      icon: "google_meet",
      description:
        dgettext_noop(
          "integrations_video",
          "Full OAuth integration with automatic room creation"
        ),
      button_text: "Connect Google Meet",
      click_event: "connect_google_meet",
      circuit_breaker_enabled: true
    },
    teams: %{
      family: :oauth,
      display_name: "Microsoft Teams",
      credentials: %{
        required: [],
        credential_pairs: [
          tenant_id: :tenant_id_encrypted,
          teams_user_id: :teams_user_id_encrypted
        ],
        url_fields: []
      },
      rooms: [:held_as_calendar_event, :updated_on_reschedule],
      icon: "teams",
      description:
        dgettext_noop(
          "integrations_video",
          "Enterprise OAuth integration with organisational accounts"
        ),
      button_text: "Connect Teams",
      click_event: "connect_teams",
      circuit_breaker_enabled: true
    },
    zoom: %{
      family: :oauth,
      display_name: "Zoom",
      credentials: @oauth_credentials,
      rooms: [:updated_on_reschedule],
      icon: "zoom",
      description:
        dgettext_noop(
          "integrations_video",
          "OAuth integration with automatic Zoom meeting creation"
        ),
      button_text: "Connect Zoom",
      click_event: "connect_zoom",
      circuit_breaker_enabled: true
    },
    kmeet: %{
      family: :other,
      display_name: "kMeet",
      credentials: @no_credentials,
      rooms: [],
      icon: "kmeet",
      description:
        dgettext_noop("integrations_video", "Infomaniak's hosted video meetings, Swiss-based"),
      button_text: "Connect kMeet",
      click_event: "connect_kmeet",
      circuit_breaker_enabled: false
    },
    jitsi: %{
      family: :other,
      display_name: "Jitsi Meet",
      # The App ID and secret are not listed: `credential_pairs` makes a
      # credential mandatory, and these are optional. The schema encrypts
      # `client_id` and `client_secret` whenever they are present regardless.
      credentials: %{required: [:base_url], credential_pairs: [], url_fields: [:base_url]},
      rooms: [],
      icon: "jitsi",
      description: dgettext_noop("integrations_video", "Your own Jitsi Meet server"),
      button_text: "Connect Jitsi",
      click_event: "connect_jitsi",
      circuit_breaker_enabled: false
    },
    nextcloud_talk: %{
      probe_on_create: true,
      family: :other,
      display_name: "Nextcloud Talk",
      credentials: %{
        required: [:base_url],
        credential_pairs: [
          client_id: :client_id_encrypted,
          client_secret: :client_secret_encrypted
        ],
        url_fields: [:base_url]
      },
      rooms: [:deleted_after_meeting, :updated_on_reschedule],
      icon: "nextcloud_talk",
      description:
        dgettext_noop(
          "integrations_video",
          "A Talk conversation on your own Nextcloud for every booking"
        ),
      button_text: "Connect Nextcloud Talk",
      click_event: "connect_nextcloud_talk",
      circuit_breaker_enabled: true
    },
    whereby: %{
      probe_on_create: true,
      family: :other,
      display_name: "Whereby",
      credentials: %{
        required: [],
        credential_pairs: [api_key: :api_key_encrypted],
        url_fields: []
      },
      rooms: [:deleted_after_meeting],
      icon: "whereby",
      description:
        dgettext_noop(
          "integrations_video",
          "API key integration with automatic room creation"
        ),
      button_text: "Connect Whereby",
      click_event: "connect_whereby",
      circuit_breaker_enabled: true
    },
    custom: %{
      family: :other,
      display_name: "Custom Video Link",
      credentials: %{
        required: [:custom_meeting_url],
        credential_pairs: [],
        url_fields: [:custom_meeting_url]
      },
      rooms: [],
      icon: "custom",
      description:
        dgettext_noop("integrations_video", "Any video platform with static meeting URLs"),
      button_text: "Add Custom Link",
      click_event: "connect_custom",
      circuit_breaker_enabled: false
    }
  }

  # How each provider connects, from its spec. Video has no CalDAV or
  # subscription providers, so those families are simply empty here.
  @provider_families Enum.group_by(@providers ++ @dev_only_providers, &@specs[&1].family)

  # Keyed by both the atom and the string form of every provider, so the two
  # forms of the same provider cannot get different answers out of the
  # predicates below.
  @family_index Families.build_index(@provider_families, @providers ++ @dev_only_providers)

  @rooms_deleted_after_meeting for p <- @providers,
                                   :deleted_after_meeting in @specs[p].rooms,
                                   do: p
  @rooms_held_as_calendar_events for p <- @providers,
                                     :held_as_calendar_event in @specs[p].rooms,
                                     do: p
  @rooms_updated_on_reschedule for p <- @providers,
                                   :updated_on_reschedule in @specs[p].rooms,
                                   do: p

  @metadata_fields [:icon, :description, :button_text, :click_event, :circuit_breaker_enabled]

  defp provider_settings do
    Config.video_provider_settings()
  end

  @doc false
  @spec provider_enabled?(atom()) :: boolean()
  def provider_enabled?(type) when is_atom(type) do
    ProviderToggle.enabled?(provider_settings(), type, default_enabled: true)
  end

  defp effective_providers(include_dev) do
    ProviderConfigHelper.effective_providers(
      @providers,
      @dev_only_providers,
      include_dev,
      &provider_enabled?/1
    )
  end

  @doc """
  Returns all production video providers (enabled only).
  """
  @spec all_providers() :: list(atom())
  def all_providers, do: effective_providers(false)

  @doc """
  Returns all providers including development-only (enabled only).
  """
  @spec all_providers_with_dev() :: list(atom())
  def all_providers_with_dev, do: effective_providers(true)

  @doc """
  Checks if a provider is valid.
  """
  @spec valid_provider?(atom()) :: boolean()
  def valid_provider?(provider) when is_atom(provider) do
    provider in all_providers_with_dev()
  end

  def valid_provider?(_provider), do: false

  @doc """
  Gets full metadata for a provider.

  Returns a map with icon, description, button_text, click_event, and circuit_breaker_enabled fields.
  """
  @spec metadata(atom()) :: %{
          required(:icon) => String.t(),
          required(:description) => String.t(),
          required(:button_text) => String.t(),
          required(:click_event) => String.t() | nil,
          required(:circuit_breaker_enabled) => boolean()
        }
  def metadata(provider) when is_atom(provider) do
    case Map.fetch(@specs, provider) do
      {:ok, spec} -> Map.take(spec, @metadata_fields)
      :error -> unknown_metadata(provider)
    end
  end

  defp unknown_metadata(provider) do
    %{
      icon: Atom.to_string(provider),
      description: "",
      button_text: "Connect",
      click_event: nil,
      circuit_breaker_enabled: false
    }
  end

  @doc """
  Gets icon identifier for a provider.
  """
  @spec icon(atom()) :: String.t()
  def icon(provider), do: metadata(provider).icon

  @doc """
  Gets description for a provider.
  """
  @spec description(atom()) :: String.t()
  def description(provider) do
    Gettext.dgettext(
      TymeslotWeb.Gettext,
      "integrations_video",
      metadata(provider).description
    )
  end

  @doc """
  Gets button text for a provider.
  """
  @spec button_text(atom()) :: String.t()
  def button_text(provider), do: metadata(provider).button_text

  @doc """
  Gets click event name for a provider.
  """
  @spec click_event(atom()) :: String.t() | nil
  def click_event(provider), do: metadata(provider).click_event

  @doc """
  Checks if provider requires circuit breaker monitoring.
  """
  @spec circuit_breaker_enabled?(atom()) :: boolean()
  def circuit_breaker_enabled?(provider), do: metadata(provider).circuit_breaker_enabled

  @doc """
  Parses a provider identifier (atom or string) to its canonical atom form.

  Accepts the providers in `@providers` plus the meta-value `:none`
  (used as a sentinel for "video disabled" on an integration record).
  Returns `{:error, :unknown}` for anything else — including unrelated
  atoms the system happens to know about. This is the canonical
  string↔atom converter; do not reimplement.

  This variant is **toggle-aware**: it only accepts providers that are
  currently enabled. Use it to gate new OAuth/setup flows. For operations
  on persisted integrations (where the provider may have been disabled after
  the integration was created), use `parse_known/1` instead.
  """
  @spec parse(atom() | String.t() | any()) :: {:ok, atom()} | {:error, :unknown}
  def parse(:none), do: {:ok, :none}

  def parse(provider) when is_atom(provider) do
    if valid_provider?(provider), do: {:ok, provider}, else: {:error, :unknown}
  end

  def parse("none"), do: {:ok, :none}

  def parse(provider) when is_binary(provider) do
    case Map.fetch(@provider_atoms, provider) do
      {:ok, atom} -> parse(atom)
      :error -> {:error, :unknown}
    end
  end

  def parse(_other), do: {:error, :unknown}

  @doc """
  Toggle-agnostic counterpart to `parse/1`.

  Parses a provider identifier against the full static `@providers` list,
  regardless of whether that provider is currently enabled via config.
  Use this for any operation on a persisted integration — connection tests,
  credential validation, room creation — where the provider may have been
  disabled after the integration was created.

  Returns `{:ok, provider_atom}` for any known provider (or `:none`),
  `{:error, :unknown}` for anything not in `@providers`.
  """
  @spec parse_known(atom() | String.t() | any()) :: {:ok, atom()} | {:error, :unknown}
  def parse_known(:none), do: {:ok, :none}

  def parse_known(provider) when is_atom(provider) do
    if provider in @providers, do: {:ok, provider}, else: {:error, :unknown}
  end

  def parse_known("none"), do: {:ok, :none}

  def parse_known(provider) when is_binary(provider) do
    case Map.fetch(@provider_atoms, provider) do
      {:ok, atom} -> parse_known(atom)
      :error -> {:error, :unknown}
    end
  end

  def parse_known(_other), do: {:error, :unknown}

  @doc """
  Returns the family a provider belongs to.

  Accepts the atom or the string form and answers identically for both: the
  database column and LiveView params carry the string. Anything the table
  does not know — including the `:none` sentinel — is `:other`.

  Deliberately toggle-agnostic: a persisted Zoom integration is an OAuth
  integration whether or not Zoom is currently switched on in config, and the
  reconnect UI has to keep saying so.
  """
  @spec family_of(atom() | String.t() | any()) :: Families.t()
  def family_of(provider), do: Families.of(@family_index, provider)

  @doc """
  Checks whether a provider belongs to `family`. Accepts atom or string.
  """
  @spec in_family?(atom() | String.t() | any(), Families.t()) :: boolean()
  def in_family?(provider, family), do: family_of(provider) == family

  @doc """
  Checks whether a provider uses OAuth for setup/reconnect.
  Accepts atom or string.
  """
  @spec oauth_provider?(atom() | String.t() | any()) :: boolean()
  def oauth_provider?(provider), do: in_family?(provider, :oauth)

  @doc """
  The providers, in their stored string form, whose rooms Tymeslot deletes
  some days after the meeting ends.
  """
  @spec rooms_deleted_after_meeting() :: [String.t()]
  def rooms_deleted_after_meeting,
    do: Enum.map(@rooms_deleted_after_meeting, &Atom.to_string/1)

  @doc """
  Whether a provider's room, when not attached to the event it belongs to, is
  an event of its own in the organiser's calendar, holding the meeting's start
  and end. Accepts the atom or the stored string form.
  """
  @spec room_held_as_calendar_event?(atom() | String.t()) :: boolean()
  def room_held_as_calendar_event?(provider) when is_binary(provider) do
    case Map.fetch(@provider_atoms, provider) do
      {:ok, atom} -> room_held_as_calendar_event?(atom)
      :error -> false
    end
  end

  def room_held_as_calendar_event?(provider) when is_atom(provider),
    do: provider in @rooms_held_as_calendar_events

  @doc """
  The providers, in their stored string form, whose rooms made for events on
  the dashboard calendar grid are recorded
  (`Tymeslot.CalendarGrid.EventVideoRooms`), so that they follow their event:
  those Tymeslot deletes some days after the meeting, and those held as
  calendar events of their own.
  """
  @spec rooms_recorded_for_grid_events() :: [String.t()]
  def rooms_recorded_for_grid_events,
    do:
      Enum.map(
        @rooms_deleted_after_meeting ++ @rooms_held_as_calendar_events,
        &Atom.to_string/1
      )

  @doc """
  Whether a provider's rooms hold the meeting's time or name, so a reschedule
  must update the room on the provider. Accepts the atom or the stored string
  form.
  """
  @spec rooms_updated_on_reschedule?(atom() | String.t()) :: boolean()
  def rooms_updated_on_reschedule?(provider) when is_binary(provider) do
    case Map.fetch(@provider_atoms, provider) do
      {:ok, atom} -> rooms_updated_on_reschedule?(atom)
      :error -> false
    end
  end

  def rooms_updated_on_reschedule?(provider) when is_atom(provider),
    do: provider in @rooms_updated_on_reschedule

  @doc """
  Gets the display name for a provider.
  """
  @spec display_name(atom()) :: String.t()
  def display_name(provider) do
    case Map.fetch(@specs, provider) do
      {:ok, spec} -> spec.display_name
      :error -> "Unknown Provider"
    end
  end

  @doc """
  Gets the provider module for a given provider type.
  """
  @spec get_provider_module(atom()) :: module() | nil
  def get_provider_module(provider) do
    Map.get(@modules, provider)
  end

  @doc """
  What an integration with `provider` must hold. Accepts the atom or the
  stored string form, whether or not the provider is enabled; one not known
  here, the `:none` sentinel included, requires nothing.
  """
  @spec credential_spec(atom() | String.t() | any()) :: credential_spec()
  def credential_spec(provider) do
    with {:ok, type} <- parse_known(provider),
         {:ok, spec} <- Map.fetch(@specs, type) do
      spec.credentials
    else
      _unknown -> @no_credentials
    end
  end

  @doc """
  Whether connecting `provider` first proves the credentials against the
  organiser's own server, a connection test charged to them.
  """
  @spec probes_on_create?(atom()) :: boolean()
  def probes_on_create?(provider) do
    case Map.fetch(@specs, provider) do
      {:ok, spec} -> Map.get(spec, :probe_on_create, false)
      :error -> false
    end
  end

  @doc """
  The provider module for `provider`, whether or not the provider is enabled:
  an integration connected before a provider was switched off keeps working
  until it is disconnected. Only starting something new (connecting, the
  provider picker) honours the switch.
  """
  @spec get_provider(atom()) :: {:ok, module()} | {:error, String.t()}
  def get_provider(provider) do
    case get_provider_module(provider) do
      nil -> {:error, "Unknown video provider type: #{provider}"}
      module -> {:ok, module}
    end
  end

  @doc """
  How long room creation on `provider` can wait on the network, in
  milliseconds: the `room_creation_budget_ms/0` it declares, or 0 for a
  provider that builds its room without a network call.

  Without a provider, or for one not known here, the largest budget any
  provider declares.
  """
  @spec room_creation_budget_ms(atom() | nil) :: non_neg_integer()
  def room_creation_budget_ms(provider \\ nil) do
    case get_provider(provider) do
      {:ok, module} -> declared_budget_ms(module)
      {:error, _unknown} -> Enum.max(Enum.map(known_providers(), &room_creation_budget_ms/1))
    end
  end

  defp declared_budget_ms(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :room_creation_budget_ms, 0),
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      do: apply(module, :room_creation_budget_ms, []),
      else: 0
  end

  @doc """
  Returns provider strings for changeset inclusion validation on persisted rows.

  This is toggle-agnostic: it always returns all providers in `@providers`,
  ensuring that existing DB rows for a now-disabled provider still pass
  changeset validation.
  """
  @spec provider_constraint_list_all() :: list(String.t())
  def provider_constraint_list_all do
    Enum.map(@providers, &Atom.to_string/1)
  end

  @doc """
  Returns every video provider this codebase knows about, as atoms
  (`@providers` plus `@dev_only_providers`), regardless of whether it is
  currently enabled via config.

  Toggle-agnostic like `provider_constraint_list_all/0`, but atoms rather
  than strings and including the development-only providers. Use this, not
  `all_providers/0` or `all_providers_with_dev/0`, for anything that must
  keep working for a provider a host already connected before it was
  disabled or is only available in dev, such as `Tymeslot.Bookings.Activation`
  deciding whether a meeting's provider creates its room through an API call.
  """
  @spec known_providers() :: list(atom())
  def known_providers, do: @providers ++ @dev_only_providers
end
