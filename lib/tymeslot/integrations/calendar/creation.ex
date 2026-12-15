defmodule Tymeslot.Integrations.Calendar.Creation do
  @moduledoc """
  Business logic for creating calendar integrations with validation and
  enforcing primary-integration invariants.
  """

  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Auth
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Connection
  alias Tymeslot.Integrations.Calendar.Ics.Feed
  alias Tymeslot.Integrations.Calendar.InputValidation, as: CalendarInputValidation
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Providers.ProviderRegistry
  alias Tymeslot.Integrations.Calendar.Shared.ErrorHandler
  alias Tymeslot.Integrations.Calendar.Shared.PathUtils
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Utils.SanitizeMerge
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  @type user_id :: pos_integer()

  @typedoc "Why a creation entry point refused, in the shape the web layer renders."
  @type refusal ::
          {:form_errors, %{String.t() => term()}}
          | {:changeset, Ecto.Changeset.t()}
          | {:rate_limited, String.t()}
          | AccountTotals.refusal()
          | :unattributable
          | :reauthentication_required

  @caldav_provider_strings ProviderConfig.caldav_based_provider_strings()

  @doc """
  Validates incoming params (security-aware), creates the integration with
  `create/2`, and ensures the first integration becomes primary.

  Connecting an account needs a recent sign-in (`admit_write/2`).
  `:metadata` carries the client for the validation's security log.

  Returns:
    {:ok, %CalendarIntegrationSchema{}}
    {:error, {:form_errors, map()}}
    {:error, {:changeset, %Ecto.Changeset{}}}
    {:error, {:rate_limited, String.t()}}
    {:error, {:total_reached, :calendar_integrations}}
    {:error, :unattributable}
    {:error, :reauthentication_required}
    {:error, term()}
  """
  @spec create_with_validation(user_id(), %{String.t() => term()}, keyword()) ::
          {:ok, Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t()}
          | {:error,
             {:form_errors, %{String.t() => term()}}
             | {:changeset, Ecto.Changeset.t()}
             | {:rate_limited, String.t()}
             | :unattributable
             | term()}
  def create_with_validation(user_id, params, opts \\ [])
      when is_integer(user_id) and is_map(params) do
    metadata = Keyword.get(opts, :metadata, %{})

    with :ok <- check_creatable_provider(params["provider"]),
         {:ok, sanitized} <-
           CalendarInputValidation.validate_calendar_integration_form(params, metadata: metadata),
         :ok <- admit_write(user_id, opts),
         validated <- SanitizeMerge.merge(params, sanitized),
         :ok <- check_no_duplicate_calendar(user_id, validated),
         {:ok, integration} <- create(validated, user_id) do
      {:ok, integration}
    else
      refusal -> refusal(refusal)
    end
  end

  @doc """
  Creates a calendar integration from params that have already passed form
  validation, with provider-specific parsing and the pre-validation probe.

  It asks for no recent sign-in: it is for system callers (seeding, dev
  tooling). A user's own connection goes through `create_with_validation/3`.
  """
  @spec create(%{String.t() => term()}, user_id()) ::
          {:ok, CalendarIntegrationSchema.t()} | {:error, Ecto.Changeset.t() | term()}
  def create(params, user_id) when is_map(params) and is_integer(user_id) do
    # The changeset runs before the pre-validation probe, not after it. A
    # submission it rejects is decided entirely in-process, while the probe is
    # an outbound request to an address the organiser typed and is metered as
    # one; charging their connection budget for a local rejection is what made a
    # save report itself as too many connection tests.
    with {:ok, attrs} <- prepare_attrs(params, user_id),
         :ok <- CalendarIntegrationSchema.validate_new(attrs),
         {:ok, attrs} <- prevalidate_config(attrs) do
      Management.create_calendar_integration(attrs)
    end
  end

  @doc """
  Validates and creates a calendar subscription from the feed URL form.

  Separate from `create_with_validation/3` because a subscription shares
  almost nothing with the CalDAV-family path: no credentials, no discovery
  round trip, no calendar selection, and a feed URL that must be stored
  encrypted rather than in `base_url`. Its single calendar is built here,
  read-only, so it can never be resolved as a booking target.

  Needs a recent sign-in as `create_with_validation/3` does. Returns the same
  result shapes.
  """
  @spec create_subscription_with_validation(user_id(), %{String.t() => term()}, keyword()) ::
          {:ok, Tymeslot.Integrations.Calendar.CalendarIntegrationSchema.t()}
          | {:error, refusal()}
  def create_subscription_with_validation(user_id, params, opts)
      when is_integer(user_id) and is_map(params) do
    metadata = Keyword.get(opts, :metadata, %{})

    with {:ok, sanitized} <-
           CalendarInputValidation.validate_ics_subscription_form(params, metadata: metadata),
         :ok <- admit_write(user_id, opts),
         :ok <- check_no_duplicate_subscription(user_id, sanitized["url"]),
         attrs <- subscription_attrs(user_id, sanitized),
         # Ahead of the probe, for the reason given in `create/2`.
         :ok <- CalendarIntegrationSchema.validate_new(attrs),
         {:ok, attrs} <- probe_subscription(attrs, user_id),
         # A subscription is never made the primary: it can never receive a
         # booking, and `PrimaryElection.adopt_if_vacant/1` refuses a read-only
         # provider.
         {:ok, integration} <- Management.create_calendar_integration(attrs) do
      enqueue_initial_sync(integration)
      {:ok, integration}
    else
      refusal -> refusal(refusal)
    end
  end

  @doc """
  Lets a submission that has passed form validation through to a write: it
  needs a recent sign-in, `opts[:session_token]` being the acting browser's
  session token (`Tymeslot.Auth.RecentAuth`), and room under the account's
  total of calendar integrations (`Tymeslot.AccountLimits.AccountTotals`), and is
  then charged to the write budget (`check_write_budget/1`), so a refused one
  costs nothing.

  The total is checked again under the lock the insert takes
  (`Management.insert_integration/1`); checking it here as well refuses a
  submission before it probes the server it names.
  """
  @spec admit_write(user_id(), keyword()) ::
          :ok
          | {:error,
             :reauthentication_required | AccountTotals.refusal() | {:rate_limited, String.t()}}
  def admit_write(user_id, opts) do
    with :ok <- Auth.require_recent_authentication(user_id, opts[:session_token]),
         :ok <- AccountTotals.check(:calendar_integrations, user_id),
         do: check_write_budget(user_id)
  end

  @doc """
  Charges one token from the integration-write budget, for a submission that has
  already passed form validation.

  Lives here, and is called by every calendar creation entry point (including
  `Exchange.Creation`'s), because the charge has to sit *after* the validation
  step and validation happens in this layer, not in the LiveComponent. Charging
  in the handler instead spent a token on every mistyped field: a form refused
  by validation writes nothing, and the budget meters writes.

  The refusal comes back tagged the way a `ConnectionProbe` refusal does, so the
  web layer has one refusal shape to render rather than two.
  """
  @spec check_write_budget(user_id()) :: :ok | {:error, {:rate_limited, String.t()}}
  def check_write_budget(user_id) when is_integer(user_id) and user_id > 0 do
    case RateLimiter.check(:integration_write, user_id) do
      :ok -> :ok
      {:error, :rate_limited, message} -> {:error, {:rate_limited, message}}
    end
  end

  # A refusal from either creation pipeline, in the shape the web layer
  # renders. A rate-limit refusal (the write budget's, or
  # `prevalidate_config/1`'s) passes up still tagged; see its doc.
  defp refusal({:error, %Ecto.Changeset{} = cs}), do: {:error, {:changeset, cs}}
  defp refusal({:error, {:rate_limited, _message}} = refused), do: refused
  defp refusal({:error, {:total_reached, _kind}} = refused), do: refused
  defp refusal({:error, errors}) when is_map(errors), do: {:error, {:form_errors, errors}}

  # `:duplicate_integration`, `:unattributable`, `:reauthentication_required`.
  defp refusal({:error, reason}) when is_atom(reason), do: {:error, reason}

  # A fresh subscription contributes zero busy time until the fallback sweep
  # next runs, up to `@subscription_interval` later, while showing as
  # connected. Enqueueing here closes that gap; a failure to enqueue is
  # non-fatal since the sweep will still pick the integration up.
  defp enqueue_initial_sync(integration) do
    case SyncIcsCalendarWorker.enqueue(integration.id) do
      {:ok, _outcome} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to enqueue initial subscription sync",
          calendar_integration_id: integration.id,
          error: LogFormat.reason(reason)
        )

        :ok
    end
  end

  # A feed URL is a credential, so it is never stored in a plaintext column —
  # including the one used for duplicate detection. Matching on its digest
  # dedupes exactly as well without writing the secret twice.
  defp check_no_duplicate_subscription(user_id, url) do
    account_id = subscription_account_id(url)

    case CalendarIntegrationQueries.get_any_by_account_for_user(user_id, "ics_url", account_id) do
      {:ok, _existing} -> {:error, :duplicate_integration}
      {:error, :not_found} -> :ok
    end
  end

  defp subscription_account_id(url) do
    :sha256 |> :crypto.hash(url) |> Base.encode16(case: :lower)
  end

  defp subscription_attrs(user_id, %{"name" => name, "url" => url} = params) do
    %{
      user_id: user_id,
      name: name,
      provider: "ics_url",
      # Only the origin is stored in the clear: enough for the dashboard to
      # show where the feed comes from, useless to anyone who reads the row.
      base_url: subscription_origin(url),
      subscription_url: url,
      provider_account_id: subscription_account_id(url),
      calendar_paths: [],
      calendar_list: [subscription_calendar(params)],
      is_active: true,
      all_events_busy: Map.get(params, "all_events_busy", false)
    }
  end

  defp subscription_origin(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port} when is_binary(host) ->
        port_suffix = if port && port not in [80, 443], do: ":#{port}", else: ""
        "#{scheme}://#{host}#{port_suffix}"

      _unparseable ->
        nil
    end
  end

  # The feed blocks availability unless the form said to show it only.
  defp subscription_calendar(params) do
    %CalendarEntry{
      id: "subscription",
      path: "subscription",
      name: "Subscribed calendar",
      type: "calendar",
      selected: true,
      read_only: true,
      blocks_availability: Map.get(params, "blocks_availability", true)
    }
  end

  # Checks the feed is reachable and parses before the integration is saved,
  # through the same rate-limited choke point the CalDAV-family path uses.
  defp probe_subscription(attrs, user_id) do
    config = %{subscription_url: attrs.subscription_url}

    case Connection.probe(:ics_url, config, {:user, user_id}) do
      {:ok, _message} ->
        {:ok, attrs}

      {:error, {:rate_limited, _message} = refusal} ->
        {:error, refusal}

      {:error, :unattributable} ->
        {:error, :unattributable}

      {:error, reason} ->
        # Feed failures get their own copy rather than the CalDAV-shaped
        # "check your credentials" phrasing: there are no credentials here,
        # only a URL the user can fix. Scoped to `:url` rather than the
        # form-level `:discovery` key the CalDAV probe reports against,
        # because this form has exactly one input and the failure is always
        # attributable to it.
        {:error, %{url: Feed.error_message(reason)}}
    end
  end

  # Keys are strings throughout: the params come from the form, and
  # `InputValidation.validate_calendar_integration_form/2` returns a
  # string-keyed map that `SanitizeMerge.merge/2` folds back into them.
  defp check_no_duplicate_calendar(user_id, params) do
    provider = params["provider"]
    url = params["url"]
    username = params["username"]
    calendar_paths = params["calendar_paths"]

    if is_binary(url) and url != "" and is_binary(username) and username != "" and
         is_binary(provider) do
      # Derive account_id using the same normalization as prepare_attrs
      {base_url, _paths} = parse_calendar_configuration(provider, url, calendar_paths)
      account_id = "#{base_url}||#{username}"

      # Check both active and inactive integrations to prevent duplicate rows
      case CalendarIntegrationQueries.get_any_by_account_for_user(user_id, provider, account_id) do
        {:ok, _existing} -> {:error, :duplicate_integration}
        {:error, :not_found} -> :ok
      end
    else
      :ok
    end
  end

  # The connection form is the only way into `create_with_validation/3`, and
  # it connects CalDAV-family servers: discovery, the connection probe and the
  # calendar selection are all CalDAV-shaped. Any other provider arriving
  # here (Google, Outlook, a feed, the dev-only debug provider) would be
  # created unprobed with whatever URL and credentials came with it, as would
  # one the operator has switched off.
  defp check_creatable_provider(provider) do
    with {:ok, atom} <- ProviderConfig.parse(provider),
         true <- atom in ProviderConfig.caldav_based_providers() do
      :ok
    else
      _refused -> {:error, %{generic: [unsupported_provider_message()]}}
    end
  end

  defp unsupported_provider_message,
    do: dgettext("dashboard_calendar_settings", "Unsupported provider")

  # ---------------------------
  # Param shaping and pre-validation (moved from facade)
  # ---------------------------

  @doc """
  Prepare attributes for creating an integration from UI params.
  """
  @spec prepare_attrs(%{String.t() => term()}, user_id()) ::
          {:ok,
           %{
             required(:user_id) => user_id(),
             required(:name) => String.t(),
             required(:provider) => String.t(),
             required(:base_url) => String.t(),
             required(:username) => String.t(),
             required(:password) => String.t(),
             required(:calendar_paths) => [String.t()],
             required(:provider_account_id) => String.t() | nil,
             required(:is_active) => boolean(),
             optional(:calendar_list) => [CalendarEntry.t()]
           }}
  def prepare_attrs(params, user_id) when is_map(params) and is_integer(user_id) do
    %{
      "name" => name,
      "provider" => provider,
      "url" => url,
      "username" => username,
      "password" => password,
      "calendar_paths" => calendar_paths
    } = params

    {base_url, calendar_paths_list} = parse_calendar_configuration(provider, url, calendar_paths)

    # Derive provider_account_id for CalDAV-family dedup: base_url||username
    provider_account_id =
      if is_binary(base_url) and base_url != "" and is_binary(username) and username != "",
        do: "#{base_url}||#{username}",
        else: nil

    attrs = %{
      user_id: user_id,
      name: name,
      provider: provider,
      base_url: base_url,
      username: username,
      password: password,
      calendar_paths: calendar_paths_list,
      provider_account_id: provider_account_id,
      is_active: true
    }

    attrs
    |> maybe_add_calendar_list(params["calendar_list"])
    |> ensure_calendar_list(calendar_paths_list)
    |> then(&{:ok, &1})
  end

  defp maybe_add_calendar_list(attrs, nil), do: attrs

  defp maybe_add_calendar_list(attrs, calendar_list) do
    formatted_calendar_list = Enum.map(calendar_list, &format_calendar_item/1)
    Map.put(attrs, :calendar_list, formatted_calendar_list)
  end

  defp format_calendar_item(calendar) do
    entry = calendar |> CalendarEntry.normalize() |> CalendarEntry.with_defaults()
    %{entry | selected: true}
  end

  defp ensure_calendar_list(attrs, calendar_paths_list) do
    case {Map.get(attrs, :calendar_list), calendar_paths_list} do
      {[_head | _tail], _paths} ->
        attrs

      {_empty, [_head | _tail] = paths} ->
        Map.put(attrs, :calendar_list, build_calendar_list_from_paths(paths))

      _no_paths ->
        attrs
    end
  end

  defp build_calendar_list_from_paths(paths) do
    Enum.map(paths, fn path ->
      %CalendarEntry{
        id: path,
        path: path,
        name: extract_calendar_name_from_path(path),
        selected: true
      }
    end)
  end

  defp extract_calendar_name_from_path(path) do
    path
    |> String.trim_trailing("/")
    |> String.split("/")
    |> Enum.reject(&(&1 == ""))
    |> List.last() || path
  end

  @doc false
  defp parse_calendar_configuration(_provider, url, calendar_paths) do
    cond do
      is_binary(calendar_paths) and String.trim(calendar_paths) == "" ->
        {url, []}

      is_binary(calendar_paths) and String.contains?(calendar_paths, "://") ->
        PathUtils.extract_calendar_paths(calendar_paths)

      is_binary(calendar_paths) and String.contains?(calendar_paths, ",") ->
        parse_comma_separated_paths(url, calendar_paths)

      true ->
        parse_newline_separated_paths(url, calendar_paths)
    end
  end

  defp parse_comma_separated_paths(url, calendar_paths) do
    paths =
      calendar_paths
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    {url, paths}
  end

  defp parse_newline_separated_paths(url, calendar_paths) do
    paths =
      calendar_paths
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    {url, paths}
  end

  @doc """
  Pre-validate CalDAV/Nextcloud/Radicale configuration before saving.
  OAuth providers do not need pre-validation.

  - Uses ProviderRegistry for provider validation/lookup
  - Uses Shared.ErrorHandler to sanitize provider-specific error messages

  `validate_config/1` is structural only (see
  `Tymeslot.Integrations.Calendar.Provider`); the live connectivity check that
  used to be embedded in some providers' `validate_config/1` now runs here
  explicitly, through the same rate-limited choke point
  (`Tymeslot.Integrations.Shared.ConnectionProbe`) the "Test connection" button
  uses, charged to the user submitting the form.
  """
  @spec prevalidate_config(%{required(:provider) => String.t(), optional(atom()) => term()}) ::
          {:ok, %{required(:provider) => String.t(), optional(atom()) => term()}}
          | {:error, %{discovery: String.t()} | {:rate_limited, String.t()} | :unattributable}
  def prevalidate_config(%{provider: provider} = attrs)
      when provider in @caldav_provider_strings do
    config = %{
      base_url: attrs[:base_url],
      username: attrs[:username],
      password: attrs[:password],
      calendar_paths: attrs[:calendar_paths] || [],
      provider: provider
    }

    with {:ok, provider_atom} <- ProviderRegistry.validate_provider(provider),
         {:ok, _provider_module} <- ProviderRegistry.get_provider(provider_atom) do
      case test_config(provider_atom, config, attrs[:user_id]) do
        :ok ->
          {:ok, attrs}

        # `ConnectionProbe`'s refusal is passed straight up, still tagged —
        # building copy for it is the web layer's job (see its moduledoc),
        # not this pre-validation step's.
        {:error, {:rate_limited, _message} = refusal} ->
          {:error, refusal}

        {:error, :unattributable} ->
          {:error, :unattributable}

        {:error, {:invalid_config, message}} ->
          {:error, %{discovery: message}}

        # Reported against `:discovery`, the key both CalDAV forms already use
        # for "the connection attempt itself failed". A probe failure is never
        # attributable to one input: the reason arrives as a sanitised sentence,
        # not a field, so it is shown form-level rather than guessed onto a
        # field from the wording of its message. Guessing would also be locale
        # dependent: `message` is localised, so parsing it back would pick the
        # right field in English only.
        {:error, reason} ->
          message = ErrorHandler.sanitize_error_message(reason, provider_atom)
          {:error, %{discovery: message}}
      end
    else
      # A CalDAV-family provider the operator has switched off fails
      # validation, so there is nothing to probe with, and nothing that has
      # not been probed is created.
      {:error, _error} -> {:error, %{discovery: unsupported_provider_message()}}
    end
  end

  def prevalidate_config(attrs) when is_map(attrs) do
    # OAuth providers and any non-Caldav-like providers don't need pre-validation
    {:ok, attrs}
  end

  # Structural validation, then the live probe — charged to the user submitting
  # the form, through the same choke point (`Calendar.Connection.probe/3`) the
  # "Test connection" button uses.
  #
  # The structural check belongs HERE rather than inside `probe/3`: this is the
  # one path where `config` is untrusted user input. `probe/3`'s other callers
  # probe already-persisted integrations, which must not be re-validated against
  # current input rules (see `Connection.probe/3`). Validating first also means a
  # malformed submission is rejected without ever charging a rate-limit token.
  # A `validate_config/1` refusal is already a sentence in the user's
  # language, so it is tagged and shown as it is: run through the sanitiser,
  # whose keyword matching only knows English, it would lose its meaning.
  defp test_config(provider_atom, config, user_id) do
    with {:ok, provider_module} <- ProviderRegistry.get_provider(provider_atom),
         :ok <- tag_config_refusal(provider_module.validate_config(config)),
         {:ok, _message} <- Connection.probe(provider_atom, config, {:user, user_id}) do
      :ok
    end
  end

  defp tag_config_refusal({:error, message}) when is_binary(message),
    do: {:error, {:invalid_config, message}}

  defp tag_config_refusal(result), do: result
end
