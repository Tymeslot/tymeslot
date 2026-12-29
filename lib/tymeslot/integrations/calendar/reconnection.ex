defmodule Tymeslot.Integrations.Calendar.Reconnection do
  @moduledoc """
  Business logic for reconnecting an existing CalDAV-family calendar
  integration.

  Reconnect is a unified two-phase flow regardless of whether the user is
  rotating a password, swapping accounts, or coming back to add previously
  unselected calendars:

  1. `reconnect/3` runs discovery against the supplied credentials and
     returns `{:ok, :needs_calendar_selection, payload}`. Discovery
     implicitly validates the credentials.
  2. `finalise_account_change/3` persists the new credentials and the
     calendar selection chosen by the user.

  The caller is responsible for pre-ticking the user's existing selections
  (`selected_paths/1`) in the picker UI so a same-account reconnect keeps the
  prior choices unless the user changes them.

  The calendars other people delegated to the account survive a reconnect,
  whether or not it changes the account: they are the owner's own setting,
  not the login's. A CalDAV-family discovery is given the calendars the
  integration lists, so a delegated one is only dropped when the server says
  it is gone (`CalDAV.ProxyDiscovery`). An Exchange discovery reads the
  login's own mailbox alone, and the stored calendars of the mailboxes the
  integration lists are carried over as they are
  (`Selection.against_listed_mailboxes/2`). Reading them would let one
  mailbox the login can no longer open fail the reconnect, and the list
  cannot be edited until the login works again; the next sync reports such a
  mailbox instead.

  The `_for_user` entry points act for a signed-in user and need a recent
  sign-in (`:session_token`, see `Tymeslot.Auth.RecentAuth`): new
  credentials can point the integration at another account.
  """

  alias Tymeslot.Auth
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Connection
  alias Tymeslot.Integrations.Calendar.IntegrationLookup
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Calendar.Orchestration.Workflows
  alias Tymeslot.Integrations.Calendar.PrimaryElection
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.Shared.PathUtils
  alias Tymeslot.Integrations.Telemetry
  alias Tymeslot.Security.SsrfGuard
  alias Tymeslot.Utils.UriUtils

  @type integration :: CalendarIntegrationSchema.t()
  @type params :: %{optional(String.t()) => term()}

  @type reconnect_ok ::
          {:ok, :needs_calendar_selection, %{calendars: [map()], credentials: map()}}

  @type reconnect_error ::
          {:error, :invalid_credentials}
          | {:error, {:network | :timeout, String.t()}}
          | {:error, {:changeset, Ecto.Changeset.t()}}
          | {:error, term()}

  @doc """
  Reconnect an existing CalDAV-family integration.

  Always runs discovery against the supplied credentials and returns the
  full list of calendars so the caller can prompt the user to confirm or
  adjust their selection. Discovery implicitly validates credentials —
  an auth failure surfaces as `{:error, :invalid_credentials}`. A server that
  could not be reached is `{:error, {:network | :timeout, message}}`, so the
  caller can show the message on the address; any other refusal with a
  message is `{:error, message}`.

  Options (keyword):
    * `:discover` — `(provider, url, username, password -> {:ok, %{calendars: …, discovery_credentials: …}} | {:error, term()})`.
      Defaults to `Workflows.discover_and_filter_calendars/6`, closed over this
      integration's owner so the discovery is charged to them. The seam stays
      arity-4 so callers injecting a double need not know about the actor.
  """
  @spec reconnect(integration(), params(), keyword()) :: reconnect_ok() | reconnect_error()
  def reconnect(%CalendarIntegrationSchema{} = integration, params, opts \\ []) do
    default_discover = fn provider, url, username, password ->
      # Past the host breaker: a reconnect is how a server that recovered
      # gets used again, and the breaker its outage opened would refuse it.
      # The connection form asks for credentials alone, so the settings that
      # are not credentials come from the integration.
      Workflows.discover_and_filter_calendars(
        provider,
        url,
        username,
        password,
        integration.user_id,
        skip_breaker: true,
        verify_ssl: integration.verify_ssl,
        known_calendars: integration.calendar_list
      )
    end

    discover = Keyword.get(opts, :discover, default_discover)

    with :ok <- check_new_address_port(integration, Map.get(params, "url")) do
      apply_account_change(integration, params, discover)
    end
  end

  # A new address is held to the port rule before discovery connects to it.
  # The stored one is not, so an integration saved on another port can still
  # be reconnected where it is; the changeset that persists the result makes
  # the same comparison (`Tymeslot.ChangesetValidators.URL.validate_port/3`).
  defp check_new_address_port(%CalendarIntegrationSchema{base_url: stored}, url)
       when is_binary(url) do
    SsrfGuard.validate_port(PathUtils.normalize_base_url(url), saved: stored)
  end

  defp check_new_address_port(_integration, _url), do: :ok

  @doc """
  Starts `reconnect/3` for one of `user_id`'s own integrations, looked up by
  id. An integration that is not theirs is `{:error, :not_found}`, so the id
  can be taken from the browser. Needs a recent sign-in (`:session_token`).
  """
  @spec reconnect_for_user(pos_integer(), pos_integer(), params(), keyword()) ::
          reconnect_ok() | {:error, :not_found | :reauthentication_required} | reconnect_error()
  def reconnect_for_user(user_id, integration_id, params, opts \\ [])
      when is_integer(user_id) and is_integer(integration_id) and is_map(params) do
    with :ok <- Auth.require_recent_authentication(user_id, opts[:session_token]),
         {:ok, integration} <-
           IntegrationLookup.fetch_stored_integration_for_user(integration_id, user_id) do
      reconnect(integration, params)
    end
  end

  @doc """
  Finishes the account-change branch for one of `user_id`'s own integrations,
  scoped as `reconnect_for_user/4` is and needing a recent sign-in as it
  does. See `finalise_account_change/3`.
  """
  @spec finalise_for_user(
          pos_integer(),
          pos_integer(),
          %{required(:payload) => map(), required(:selected_paths) => [String.t()]},
          keyword()
        ) ::
          {:ok, integration()}
          | {:error, :not_found | :reauthentication_required}
          | {:error, :no_calendars_selected}
          | {:error, {:changeset, Ecto.Changeset.t()}}
  def finalise_for_user(
        user_id,
        integration_id,
        %{payload: payload, selected_paths: paths},
        opts \\ []
      )
      when is_integer(user_id) and is_integer(integration_id) do
    with :ok <- Auth.require_recent_authentication(user_id, opts[:session_token]),
         {:ok, integration} <-
           IntegrationLookup.fetch_stored_integration_for_user(integration_id, user_id) do
      finalise_account_change(integration, payload, paths)
    end
  end

  @doc """
  Reconnects one of `user_id`'s own CalDAV-family integrations in a single
  step and switches it back on: for a flow with no calendar picker, such as
  setup, where a paused calendar should simply work again.

  Discovery checks the new credentials as `reconnect/3` does. The calendars
  stay as they were chosen; when none of them is found any more, every
  discovered calendar is chosen instead. A paused integration is then
  reactivated, which is refused with `{:error, :duplicate_account}` when
  another active integration already uses the same account. Needs a recent
  sign-in (`:session_token`) and takes the options `reconnect/3` takes.
  """
  @spec reconnect_and_resume_for_user(pos_integer(), pos_integer(), params(), keyword()) ::
          {:ok, integration()}
          | {:error,
             :not_found | :duplicate_account | :no_calendars_selected | :reauthentication_required}
          | reconnect_error()
  def reconnect_and_resume_for_user(user_id, integration_id, params, opts \\ [])
      when is_integer(user_id) and is_integer(integration_id) and is_map(params) do
    with :ok <- Auth.require_recent_authentication(user_id, opts[:session_token]),
         {:ok, integration} <-
           IntegrationLookup.fetch_stored_integration_for_user(integration_id, user_id),
         {:ok, :needs_calendar_selection, payload} <- reconnect(integration, params, opts),
         {:ok, updated} <-
           finalise_account_change(integration, payload, kept_paths(integration, payload)) do
      resume(updated)
    end
  end

  @doc """
  The paths of the calendars `integration` syncs now, for a reconnect picker
  to come up with them ticked. Read from the calendar list as well as from
  `calendar_paths`, which only the CalDAV families keep.
  """
  @spec selected_paths(integration()) :: [String.t()]
  def selected_paths(%CalendarIntegrationSchema{} = integration) do
    Enum.uniq(
      Enum.filter(integration.calendar_paths || [], &is_binary/1) ++
        Selection.derive_selected_paths(integration.calendar_list || [])
    )
  end

  defp kept_paths(%CalendarIntegrationSchema{} = integration, %{calendars: calendars}) do
    chosen = selected_paths(integration)
    discovered = Enum.map(calendars, &CalendarEntry.normalize(&1).path)

    case Enum.filter(discovered, fn path ->
           Enum.any?(chosen, &UriUtils.uri_safe_match?(path, &1))
         end) do
      [] -> discovered
      kept -> kept
    end
  end

  defp resume(%CalendarIntegrationSchema{is_active: true} = integration), do: {:ok, integration}

  defp resume(%CalendarIntegrationSchema{} = integration) do
    case Management.reconnect_integration(integration, %{is_active: true}) do
      {:ok, resumed} -> {:ok, resumed}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, {:changeset, changeset}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Persist the new URL, credentials, and calendar selection picked by the
  user. Returns `{:error, :no_calendars_selected}` if the selection is
  empty.
  """
  @spec finalise_account_change(integration(), map(), [String.t()]) ::
          {:ok, integration()}
          | {:error, :no_calendars_selected}
          | {:error, {:changeset, Ecto.Changeset.t()}}
  def finalise_account_change(%CalendarIntegrationSchema{} = integration, payload, selected_paths) do
    valid_paths = Enum.filter(selected_paths, fn p -> is_binary(p) and p != "" end)

    if valid_paths == [] do
      {:error, :no_calendars_selected}
    else
      do_finalise_account_change(integration, payload, valid_paths)
    end
  end

  defp do_finalise_account_change(
         %CalendarIntegrationSchema{} = integration,
         payload,
         selected_paths
       ) do
    %{credentials: creds, calendars: calendars} = payload

    # The selection is the one just made.
    calendar_list =
      Enum.map(calendars, fn cal ->
        entry = CalendarEntry.normalize(cal)
        %{entry | selected: Enum.any?(selected_paths, &UriUtils.uri_safe_match?(entry.path, &1))}
      end)

    credential_attrs = %{
      base_url:
        creds
        |> Map.get(:url)
        |> to_string()
        |> PathUtils.normalize_base_url(),
      username: Map.get(creds, :username),
      password: Map.get(creds, :password)
    }

    # A submitted path that matches no discovered calendar would persist an
    # empty `calendar_paths` behind a successful "reconnected" flash, leaving
    # the integration syncing nothing. Refuse on the derived selection, not on
    # the submitted list, which was already checked by the caller.
    if Selection.derive_selected_paths(calendar_list) == [] do
      {:error, :no_calendars_selected}
    else
      persist_account_change(integration, calendar_list, credential_attrs)
    end
  end

  # Whether each calendar blocks is carried over from the row as it stands
  # under its lock, not from `integration`, read before it: reconnecting
  # undoes neither the owner's choices nor one made in between. A booking
  # calendar stays selected and blocking whatever was ticked
  # (`Blocking.replace_selection/2`).
  defp persist_account_change(integration, calendar_list, credential_attrs) do
    build = fn stored ->
      {Selection.carry_blocking_choices(calendar_list, stored.calendar_list), credential_attrs}
    end

    case Blocking.replace_selection(integration, build) do
      # Discovery has just reached the server with these credentials, so a
      # breaker its earlier failures opened is closed rather than left to
      # refuse the reconnected integration until it times out.
      {:ok, updated} ->
        Connection.reset_host_breaker(updated)
        adopt_if_vacant(updated)
        Telemetry.reconnected(:calendar, updated.provider)
        {:ok, updated}

      {:error, %Ecto.Changeset{} = cs} ->
        {:error, {:changeset, cs}}

      {:error, :not_found} ->
        {:error, :not_found}
    end
  end

  # A calendar the system paused gave up its place as the primary, and nothing
  # may have taken it. An inactive one is adopted when it is switched back on.
  defp adopt_if_vacant(%CalendarIntegrationSchema{is_active: true} = integration) do
    PrimaryElection.under_lock(integration.user_id, fn ->
      PrimaryElection.adopt_if_vacant(integration)
    end)
  end

  defp adopt_if_vacant(_inactive), do: :ok

  defp apply_account_change(%CalendarIntegrationSchema{} = integration, params, discover) do
    case discover.(
           integration.provider,
           Map.get(params, "url"),
           Map.get(params, "username"),
           Map.get(params, "password")
         ) do
      {:ok, %{calendars: calendars, discovery_credentials: credentials}} ->
        {:ok, :needs_calendar_selection,
         %{
           calendars: Selection.against_listed_mailboxes(integration, calendars),
           credentials: credentials
         }}

      # Discovery hands back `{category, message}`, with the category derived
      # from the raw provider error before the message was localised. Branch
      # on the category only: `message` is display text and, once translated,
      # carries no English keywords left to match on.
      {:error, {:auth, _message}} ->
        {:error, :invalid_credentials}

      {:error, {category, message}}
      when category in [:network, :timeout] and is_binary(message) ->
        {:error, {category, message}}

      {:error, {_category, message}} when is_binary(message) ->
        {:error, message}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
