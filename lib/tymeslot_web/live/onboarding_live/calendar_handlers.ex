defmodule TymeslotWeb.OnboardingLive.CalendarHandlers do
  @moduledoc """
  Calendar connection event handlers for the onboarding flow.

  Choosing a tile acts at once: Google and Outlook go out to the provider's
  sign-in, while Apple Calendar and other CalDAV servers open an inline
  credential form whose discovery and integration creation run in the
  background. Apple Calendar is the CalDAV family's iCloud member (`:apple`),
  whose server address is fixed, so its form asks only for the Apple ID
  email and an app-specific password.

  A calendar that makes the page bookable starts the reveal of the host's
  week on the stage (`WeekReveal`).

  Connecting needs a recent sign-in (`Tymeslot.Auth.RecentAuth`); the
  browser's session token goes with every connection, and a host whose
  sign-in is no longer recent is asked to confirm who they are
  (`ConfirmIdentityComponent`) before a form opens or a provider is visited.
  """

  use TymeslotWeb, :verified_routes
  use Gettext, backend: TymeslotWeb.Gettext

  alias Phoenix.Component
  alias Phoenix.LiveView
  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Auth
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.DisplayHelpers
  alias Tymeslot.Integrations.Calendar.InputValidation, as: CalendarInputValidation
  alias Tymeslot.Integrations.Calendar.OAuth
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Reconnection
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Live.Dashboard.Shared.DashboardHelpers
  alias TymeslotWeb.OnboardingLive.NavigationHandlers
  alias TymeslotWeb.OnboardingLive.ThemeHandlers
  alias TymeslotWeb.OnboardingLive.WeekReveal

  require Logger
  require Phoenix.LiveView

  @doc """
  Initiates Google Calendar OAuth and redirects the user externally.
  """
  @spec handle_connect_google(Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_connect_google(socket) do
    user = socket.assigns.current_user

    opts =
      maybe_put_login_hint(
        [return_to: oauth_return_path(socket), session_token: socket.assigns.session_token],
        Auth.google_signup_login_hint(user)
      )

    :google |> OAuth.initiate(user.id, opts) |> follow_oauth(socket)
  end

  defp follow_oauth({:ok, url}, socket), do: {:noreply, LiveView.redirect(socket, external: url)}

  defp follow_oauth({:error, :reauthentication_required}, socket) do
    ConfirmIdentityComponent.request()
    {:noreply, socket}
  end

  defp follow_oauth({:error, msg}, socket),
    do: {:noreply, LiveView.put_flash(socket, :error, msg)}

  # The provider sends the host back to the calendar step on the route they
  # left from (the dev and debug routes have their own `base_path`). A host
  # sent back from the share step keeps that through the redirect, so
  # connecting still leads straight back to the share step.
  defp oauth_return_path(%{assigns: %{base_path: base_path} = assigns}) do
    path = base_path <> "/connect_calendar"

    if assigns[:returning_to_share],
      do: path <> "?" <> URI.encode_query(return: "share"),
      else: path
  end

  defp maybe_put_login_hint(opts, nil), do: opts
  defp maybe_put_login_hint(opts, email), do: Keyword.put(opts, :login_hint, email)

  @doc """
  Initiates Outlook Calendar OAuth and redirects the user externally.
  """
  @spec handle_connect_outlook(Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_connect_outlook(socket) do
    user_id = socket.assigns.current_user.id

    :outlook
    |> OAuth.initiate(user_id,
      return_to: oauth_return_path(socket),
      session_token: socket.assigns.session_token
    )
    |> follow_oauth(socket)
  end

  @doc """
  Acts on the tile the host chose: the OAuth providers redirect out, and
  Apple Calendar and CalDAV open their inline form. Anything else, such as a
  forged option, is ignored.
  """
  @spec handle_choose_provider(String.t(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_choose_provider("google", socket), do: handle_connect_google(socket)
  def handle_choose_provider("outlook", socket), do: handle_connect_outlook(socket)
  def handle_choose_provider("apple", socket), do: open_form(socket, :connecting_apple)
  def handle_choose_provider("caldav", socket), do: open_form(socket, :connecting_caldav)
  def handle_choose_provider(_option, socket), do: {:noreply, socket}

  @doc """
  Reconnects one of the host's paused calendars, named by id: an OAuth
  provider goes out to its sign-in again, whose return switches the
  calendar back on; Apple Calendar and CalDAV open their form to take a new
  password. An id that is not one of the host's calendars is ignored.
  """
  @spec handle_reconnect(String.t(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_reconnect(id, socket) do
    with {id, ""} <- Integer.parse(id),
         %{} = calendar <- Enum.find(socket.assigns.connected_calendars, &(&1.id == id)) do
      reconnect(calendar, socket)
    else
      _not_theirs -> {:noreply, socket}
    end
  end

  defp reconnect(%{provider: "google"}, socket), do: handle_connect_google(socket)
  defp reconnect(%{provider: "outlook"}, socket), do: handle_connect_outlook(socket)

  defp reconnect(%{provider: "apple"} = calendar, socket),
    do: open_form(socket, :connecting_apple, calendar)

  defp reconnect(calendar, socket) do
    if ProviderConfig.caldav_based?(calendar.provider),
      do: open_form(socket, :connecting_caldav, calendar),
      else: {:noreply, socket}
  end

  # A reconnect starts from what is known of the calendar, bar its password.
  # The control that opened the form is gone with the tiles, so the focus
  # moves to the form's first field. Saving it needs a recent sign-in, so the
  # form opens only after one, before anything is typed into it.
  defp open_form(socket, state, calendar \\ nil) do
    if ConfirmIdentityComponent.recent_or_request(socket),
      do: show_form(socket, state, calendar),
      else: {:noreply, socket}
  end

  defp show_form(socket, state, calendar) do
    first_field = if state == :connecting_apple, do: "apple_username", else: "caldav_url"

    {:noreply,
     socket
     |> Component.assign(
       calendar_state: state,
       reconnecting_calendar: calendar && %{id: calendar.id, base_url: calendar.base_url},
       caldav_form_data: known_fields(calendar),
       caldav_form_errors: %{}
     )
     |> LiveView.push_event("focus", %{id: first_field})}
  end

  defp known_fields(nil), do: %{}

  defp known_fields(calendar),
    do: %{"url" => calendar.base_url || "", "username" => Map.get(calendar, :username) || ""}

  @doc """
  Cancels the Apple Calendar or CalDAV form and returns to the tiles, with
  the focus back on the tile that opened it.
  """
  @spec handle_cancel_caldav(Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_cancel_caldav(socket) do
    tile = "calendar-provider-#{form_provider(socket)}"

    {:noreply,
     socket
     |> Component.assign(
       calendar_state: :selecting,
       reconnecting_calendar: nil,
       caldav_form_data: %{},
       caldav_form_errors: %{},
       caldav_discovering: false
     )
     |> LiveView.push_event("focus", %{id: tile})}
  end

  @doc """
  Validates CalDAV form fields on change.
  """
  @spec handle_validate_caldav(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_validate_caldav(params, socket) do
    form_data = extract_caldav_params(params)
    {_sanitised, errors} = check_caldav_fields(socket, form_data)

    {:noreply,
     socket
     |> Component.assign(:caldav_form_data, form_data)
     |> Component.assign(:caldav_form_errors, errors)}
  end

  @doc """
  Discovers calendars from CalDAV server and creates the integration.

  The server is contacted only with what the field checks accepted, the
  address included (its port too, `Tymeslot.Security.SsrfGuard.validate_port/2`),
  and, for a new integration, only while the account is below its total of
  calendar integrations.
  """
  @spec handle_discover_caldav(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_discover_caldav(_params, %{assigns: %{caldav_discovering: true}} = socket),
    do: {:noreply, socket}

  def handle_discover_caldav(params, socket) do
    form_data = extract_caldav_params(params)
    socket = Component.assign(socket, :caldav_form_data, form_data)

    with {sanitised, errors} when errors == %{} <-
           check_caldav_fields(socket, form_data),
         :ok <- check_integration_total(socket) do
      discover_and_create_caldav(socket, sanitised)
    else
      {:error, {:total_reached, _kind} = refusal} ->
        {:noreply,
         Component.assign(socket, :caldav_form_errors, %{
           discovery: AccountTotals.message(refusal)
         })}

      {_sanitised, errors} ->
        {:noreply, Component.assign(socket, :caldav_form_errors, errors)}
    end
  end

  # A reconnect replaces a credential on an integration the account already
  # holds, so only a new one counts against the total.
  defp check_integration_total(%{assigns: %{reconnecting_calendar: nil}} = socket),
    do: Calendar.check_integration_total(socket.assigns.current_user.id)

  defp check_integration_total(_socket), do: :ok

  # -------------------------------------------------------------------
  # Private helpers
  # -------------------------------------------------------------------

  defp extract_caldav_params(params) do
    caldav_params = Map.get(params, "caldav", params)

    %{
      "url" => Map.get(caldav_params, "url", ""),
      "username" => Map.get(caldav_params, "username", ""),
      "password" => Map.get(caldav_params, "password", "")
    }
  end

  # The form on screen: Apple Calendar's, or the generic CalDAV one.
  defp form_provider(%{assigns: %{calendar_state: :connecting_apple}}), do: :apple
  defp form_provider(_socket), do: :caldav

  # A blank field is named as missing; anything else gets the same checks
  # the dashboard's connection form makes as the host types. Apple
  # Calendar's server is fixed, so its form has no address to check.
  # A reconnect's address is checked against the one it replaces, so a
  # calendar saved on a port the rule now refuses can be reconnected where it
  # is. Returns the form with each accepted field replaced by its sanitised
  # value, which is what discovery is given, and the errors by field.
  defp check_caldav_fields(socket, form_data) do
    opts =
      [metadata: DashboardHelpers.get_security_metadata(socket)] ++
        saved_address(socket.assigns.reconnecting_calendar)

    socket
    |> form_provider()
    |> required_fields()
    |> Enum.reduce({form_data, %{}}, fn {key, field, missing}, {sanitised, errors} ->
      case check_field(Map.get(form_data, key, ""), field, missing, opts) do
        {:ok, value} -> {Map.put(sanitised, key, value), errors}
        {:error, message} -> {sanitised, Map.put(errors, field, message)}
      end
    end)
  end

  defp required_fields(:apple) do
    [
      {"username", :username, dgettext("onboarding_wizard", "Apple ID email is required")},
      {"password", :password, dgettext("onboarding_wizard", "Password is required")}
    ]
  end

  defp required_fields(:caldav) do
    [
      {"url", :url, dgettext("onboarding_wizard", "Server URL is required")},
      {"username", :username, dgettext("onboarding_wizard", "Username is required")},
      {"password", :password, dgettext("onboarding_wizard", "Password is required")}
    ]
  end

  defp saved_address(%{base_url: base_url}), do: [saved: base_url]
  defp saved_address(nil), do: []

  defp check_field(value, field, missing, opts) do
    if String.trim(value) == "" do
      {:error, missing}
    else
      CalendarInputValidation.validate_single_field(field, value, opts)
    end
  end

  # CalDAV discovery and integration creation both make blocking network
  # round-trips to the remote server. Running them inline in handle_event would
  # freeze the LiveView process, so the "Discover calendars" button could never
  # render its loading state. Kick the work off with start_async and let
  # handle_discover_caldav_result/2 fold the outcome back into the socket.
  # A submit while one is already in flight is ignored by the first
  # `handle_discover_caldav/2` clause.
  defp discover_and_create_caldav(socket, form_data) do
    user_id = socket.assigns.current_user.id
    provider = form_provider(socket)
    reconnecting = socket.assigns.reconnecting_calendar

    opts = [
      session_token: socket.assigns.session_token,
      metadata: DashboardHelpers.get_security_metadata(socket)
    ]

    {:noreply,
     socket
     |> Component.assign(:caldav_discovering, true)
     |> Component.assign(:caldav_form_errors, %{})
     |> LiveView.start_async(
       :discover_caldav,
       Tasks.with_context(fn ->
         run_caldav_discovery(provider, user_id, reconnecting, form_data, opts)
       end)
     )}
  end

  # Runs in the async task process — must not touch the socket. Returns a
  # tagged result the LiveView folds back in via handle_discover_caldav_result/2.
  defp run_caldav_discovery(provider, user_id, nil, form_data, opts) do
    url = server_url(provider, form_data)
    username = form_data["username"]
    password = form_data["password"]

    case Calendar.discover_and_filter_calendars(provider, url, username, password, user_id) do
      {:ok, %{discovery_credentials: credentials}} ->
        params = %{
          "provider" => Atom.to_string(provider),
          "name" => integration_name(provider),
          "url" => credentials[:url] || url,
          "username" => credentials[:username] || username,
          "password" => credentials[:password] || password
        }

        case Calendar.create_integration_with_validation(user_id, params, opts) do
          {:ok, _integration} ->
            :created

          {:error, :reauthentication_required} ->
            :reauthentication_required

          {:error, {:form_errors, errors}} ->
            {:form_errors, errors}

          {:error, {:total_reached, _kind} = refusal} ->
            {:refused, AccountTotals.message(refusal)}

          {:error, {:changeset, changeset}} ->
            {:refused, FormErrors.first(changeset, field_labels())}

          {:error, reason} ->
            {:creation_failed, reason}
        end

      {:error, reason} ->
        {:discovery_failed, reason}
    end
  end

  # A paused calendar takes the new password and is switched back on, keeping
  # the calendars it had.
  defp run_caldav_discovery(provider, user_id, %{id: integration_id}, form_data, opts) do
    params = %{
      "url" => server_url(provider, form_data),
      "username" => form_data["username"],
      "password" => form_data["password"]
    }

    case Reconnection.reconnect_and_resume_for_user(user_id, integration_id, params, opts) do
      {:ok, _integration} -> :created
      {:error, :reauthentication_required} -> :reauthentication_required
      {:error, reason} -> {:reconnect_failed, reason}
    end
  end

  # iCloud runs on one host, the one the dashboard's Apple form locks in.
  defp server_url(:apple, _form_data), do: ProviderConfig.locked_url_for(:apple).url
  defp server_url(:caldav, form_data), do: form_data["url"]

  defp integration_name(:apple), do: dgettext("onboarding_wizard", "Apple Calendar")
  defp integration_name(:caldav), do: dgettext("onboarding_wizard", "CalDAV Calendar")

  @doc """
  Folds a CalDAV discovery async result back into the socket. Dispatched from
  `OnboardingLive.handle_async/3`.
  """
  @spec handle_discover_caldav_result(
          {:ok, term()} | {:exit, term()},
          Phoenix.LiveView.Socket.t()
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_discover_caldav_result({:ok, :created}, socket) do
    socket
    |> refresh_connected_calendars()
    |> maybe_reset_caldav_step()
    |> then(&{:noreply, Component.assign(&1, :caldav_discovering, false)})
  end

  # The form keeps what was entered; submitting again after confirming goes on.
  def handle_discover_caldav_result({:ok, :reauthentication_required}, socket) do
    ConfirmIdentityComponent.request()
    {:noreply, Component.assign(socket, :caldav_discovering, false)}
  end

  def handle_discover_caldav_result({:ok, {:form_errors, errors}}, socket) do
    {:noreply,
     socket
     |> Component.assign(:caldav_form_errors, errors)
     |> Component.assign(:caldav_discovering, false)}
  end

  def handle_discover_caldav_result({:ok, {:refused, message}}, socket) do
    {:noreply,
     socket
     |> Component.assign(:caldav_form_errors, %{discovery: message})
     |> Component.assign(:caldav_discovering, false)}
  end

  def handle_discover_caldav_result({:ok, {:creation_failed, reason}}, socket) do
    Logger.warning("CalDAV integration creation failed",
      user_id: socket.assigns.current_user.id,
      reason: LogFormat.reason(reason)
    )

    {:noreply,
     socket
     |> Component.assign(:caldav_form_errors, %{
       discovery:
         dgettext("onboarding_wizard", "Could not create calendar integration. Please try again.")
     })
     |> Component.assign(:caldav_discovering, false)}
  end

  def handle_discover_caldav_result({:ok, {:reconnect_failed, reason}}, socket) do
    {:noreply,
     socket
     |> Component.assign(:caldav_form_errors, %{discovery: reconnect_error(reason)})
     |> Component.assign(:caldav_discovering, false)}
  end

  def handle_discover_caldav_result({:ok, {:discovery_failed, reason}}, socket) do
    {:noreply,
     socket
     |> Component.assign(:caldav_form_errors, %{
       discovery: DisplayHelpers.normalize_discovery_error(reason)
     })
     |> Component.assign(:caldav_discovering, false)}
  end

  def handle_discover_caldav_result({:exit, reason}, socket) do
    Logger.error("CalDAV discovery task crashed",
      user_id: socket.assigns.current_user.id,
      reason: LogFormat.reason(reason)
    )

    {:noreply,
     socket
     |> Component.assign(:caldav_form_errors, %{
       discovery:
         dgettext(
           "onboarding_wizard",
           "Something went wrong while contacting the calendar server. Please try again."
         )
     })
     |> Component.assign(:caldav_discovering, false)}
  end

  # The dashboard's own wording for each way a reconnect is refused.
  defp reconnect_error(:invalid_credentials),
    do: dgettext("dashboard_calendar_providers", "Could not sign in with those credentials")

  defp reconnect_error(:duplicate_account),
    do:
      dgettext(
        "dashboard_calendar_settings",
        "Cannot reactivate - another active integration already uses this account"
      )

  defp reconnect_error(:not_found),
    do: dgettext("dashboard_calendar_providers", "Integration not found")

  defp reconnect_error({:changeset, changeset}), do: FormErrors.first(changeset, field_labels())

  defp reconnect_error({category, message}) when category in [:network, :timeout], do: message
  defp reconnect_error(message) when is_binary(message), do: message
  defp reconnect_error(reason), do: DisplayHelpers.connection_error_message(reason)

  defp field_labels do
    %{
      base_url: dgettext("dashboard_calendar_providers", "Server URL"),
      username: dgettext("dashboard_calendar_providers", "Username"),
      password: dgettext("dashboard_calendar_providers", "Password")
    }
  end

  defp refresh_connected_calendars(socket) do
    user_id = socket.assigns.current_user.id
    connected = Calendar.list_integrations(user_id)
    ThemeHandlers.seed_video_backgrounds(socket.assigns.profile, connected)

    socket
    |> Component.assign(:connected_calendars, connected)
    |> NavigationHandlers.assign_booking_page_live()
    |> WeekReveal.maybe_start()
  end

  # The async result can settle after the user has already navigated away from
  # the connect-calendar step (e.g. clicked Back mid-discovery). Only reset the
  # CalDAV step's UI state while the user is still looking at it — resetting it
  # from elsewhere would silently rewrite the state of a step no longer shown.
  defp maybe_reset_caldav_step(%{assigns: %{current_step: :connect_calendar}} = socket) do
    socket
    |> Component.assign(:calendar_state, :selecting)
    |> Component.assign(:reconnecting_calendar, nil)
    |> Component.assign(:caldav_form_data, %{})
    |> Component.assign(:caldav_form_errors, %{})
  end

  defp maybe_reset_caldav_step(socket), do: socket
end
