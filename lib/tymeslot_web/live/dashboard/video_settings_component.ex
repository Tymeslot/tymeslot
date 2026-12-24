defmodule TymeslotWeb.Dashboard.VideoSettingsComponent do
  @moduledoc """
  LiveComponent for managing video integrations in the dashboard.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Integrations.Shared.Providers.Directory
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.InputValidation, as: VideoInputValidation
  alias Tymeslot.Integrations.Video.ProviderConfig
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Dashboard.VideoSettings.ComponentView
  alias TymeslotWeb.Dashboard.VideoSettings.FormInput
  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Helpers.IntegrationProviders
  alias TymeslotWeb.Live.Dashboard.Shared.DashboardHelpers
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.RateLimit

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     socket
     |> assign(:integrations, [])
     |> assign(:session_token, nil)
     |> assign(:config_provider, nil)
     |> assign(:selected_provider, nil)
     |> assign(:form_errors, %{})
     |> assign(:form_values, %{})
     |> assign(:saving, false)
     |> assign(:testing_connection, nil)
     |> assign(:health_states, %{})
     |> assign(:show_picker, false)
     |> assign(:awaiting_identity, nil)
     |> assign(:nextcloud_calendars, [])
     |> assign(:copied_nextcloud_login, nil)
     |> assign(:available_video_providers, Directory.list(:video))}
  end

  @impl Phoenix.LiveComponent
  def update(%{identity_confirmed: confirmed?}, socket),
    do: ConfirmIdentityComponent.resume(socket, confirmed?, &handle_event/3)

  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> maybe_load_integrations(assigns)

    {:ok, socket}
  end

  # The integrations hub already loads the video list and health states for
  # its active tab child (one query per hub render instead of two) and
  # passes them down as the `integrations`/`health_states` props. Reuse them
  # when present; fall back to loading independently otherwise — e.g. when
  # mounted standalone via the `:video_integration` dashboard action, or when
  # a `send_update/2` targets us with a partial assign (those always want a
  # fresh reload).
  defp maybe_load_integrations(socket, %{
         integrations: _integrations,
         health_states: _health_states
       }),
       do: socket

  defp maybe_load_integrations(socket, _assigns), do: load_integrations(socket)

  @impl Phoenix.LiveComponent
  # Every way to connect from the picker needs a recent sign-in, so it opens
  # only after one: a user confirms before typing credentials, not after.
  def handle_event("show_picker", _params, socket) do
    if ConfirmIdentityComponent.recent_or_request(socket),
      do: {:noreply, assign(socket, :show_picker, true)},
      else: {:noreply, socket}
  end

  def handle_event("hide_picker", _params, socket) do
    {:noreply,
     assign(socket, show_picker: false, config_provider: nil, copied_nextcloud_login: nil)}
  end

  def handle_event("track_form_change", %{"integration" => params}, socket) do
    {:noreply, assign(socket, :form_values, params)}
  end

  # Only the server and login name enter the socket. The app password stays in
  # the calendar integration and is read again when the form is submitted.
  def handle_event("copy_nextcloud_login", %{"id" => id}, socket) do
    user_id = socket.assigns.current_user.id

    with integration_id when is_integer(integration_id) <- FormInput.integration_id(id),
         {:ok, login} <- Calendar.nextcloud_login(integration_id, user_id) do
      form_values =
        Map.merge(socket.assigns.form_values || %{}, %{
          "base_url" => login.server_url,
          "client_id" => login.username
        })

      {:noreply,
       assign(socket,
         form_values: form_values,
         form_errors: %{},
         copied_nextcloud_login: %{
           id: integration_id,
           server_url: login.server_url,
           username: login.username
         }
       )}
    else
      _unavailable ->
        {:noreply, copied_login_unavailable(socket)}
    end
  end

  def handle_event("back_to_providers", _params, socket) do
    {:noreply,
     assign(socket,
       config_provider: nil,
       form_errors: %{},
       form_values: %{},
       copied_nextcloud_login: nil
     )}
  end

  def handle_event("setup_provider", %{"provider" => provider}, socket) do
    case ProviderConfig.parse(provider) do
      {:ok, provider_atom} when provider_atom != :none ->
        if Directory.oauth?(:video, provider_atom) == true do
          initiate_oauth(socket, provider_atom)
        else
          {:noreply,
           assign(socket,
             config_provider: provider,
             show_picker: true,
             form_errors: %{},
             form_values: %{},
             nextcloud_calendars: nextcloud_calendars(socket, provider_atom),
             copied_nextcloud_login: nil
           )}
        end

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("provider_changed", %{"value" => provider}, socket) do
    {:noreply,
     assign(socket, config_provider: provider, form_errors: %{}, copied_nextcloud_login: nil)}
  end

  def handle_event("validate_field", %{"field" => field} = params, socket) do
    value = Map.get(params, "value", Map.get(socket.assigns.form_values || %{}, field, ""))

    form_values =
      (socket.assigns.form_values || %{})
      |> Map.put(field, value)
      |> Map.put("provider", socket.assigns.config_provider)

    form_errors =
      FormInput.validate_field(
        socket.assigns.form_errors || %{},
        field,
        value,
        DashboardHelpers.get_security_metadata(socket)
      )

    {:noreply, assign(socket, form_values: form_values, form_errors: form_errors)}
  end

  def handle_event("add_integration", %{"integration" => submitted}, socket) do
    user_id = socket.assigns.current_user.id
    socket = assign(socket, :form_values, submitted)

    case with_copied_app_password(submitted, socket.assigns.copied_nextcloud_login, user_id) do
      {:ok, params} ->
        create_from_form(socket, submitted, params)

      {:error, :copied_login_unavailable} ->
        {:noreply,
         socket |> copied_login_unavailable() |> assign(form_values: submitted, saving: false)}
    end
  end

  def handle_event("reconnect_integration", %{"id" => id}, socket) do
    with_integration_write(socket, id, fn user_id, integration_id ->
      case Video.get_integration(user_id, integration_id) do
        {:ok, integration} ->
          reconnect(socket, user_id, integration)

        # Credentials that no longer decrypt are precisely what re-running
        # OAuth repairs, so this state reconnects like any other rather than
        # being treated as an error. `oauth_reconnect_url/3` reads only the
        # provider, the row id and the account email, none of which are
        # encrypted, so it works on an undecryptable row.
        {:error, :requires_reencryption, integration} ->
          reconnect(socket, user_id, integration)

        {:error, :not_found} ->
          {:noreply, socket}
      end
    end)
  end

  def handle_event("toggle_integration", %{"id" => id, "active" => active}, socket)
      when active in ["true", "false"] do
    with_integration_write(socket, id, fn user_id, integration_id ->
      case Video.set_integration_active(user_id, integration_id, active == "true") do
        {:ok, _result} ->
          Flash.info(dgettext("dashboard_video", "Integration status updated"))
          notify_parent({:integration_updated, :video})
          {:noreply, load_integrations(socket)}

        {:error, :duplicate_account} ->
          Flash.error(
            dgettext(
              "dashboard_video",
              "Cannot reactivate - another active integration already uses this account"
            )
          )

          {:noreply, socket}

        {:error, _reason} ->
          Flash.error(dgettext("dashboard_video", "Failed to update integration status"))
          {:noreply, socket}
      end
    end)
  end

  def handle_event("test_connection", %{"id" => id}, socket) do
    user_id = socket.assigns.current_user.id

    # `Video.test_connection/2` routes through `ConnectionProbe`, the single
    # choke point for connection-test rate limiting: every provider, OAuth
    # included, draws from the same bucket, so no compensating guard
    # belongs here.
    case FormInput.integration_id(id) do
      nil ->
        {:noreply, socket}

      int_id ->
        provider = get_provider_name(socket, int_id)

        socket =
          socket
          |> assign(:testing_connection, int_id)
          |> start_async(
            :test_connection,
            Tasks.with_context(fn -> {provider, Video.test_connection(user_id, int_id)} end)
          )

        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:test_connection, {:ok, {provider, result}}, socket) do
    case result do
      {:ok, message} ->
        Flash.info(IntegrationProviders.format_test_success_message(provider, message))

      {:error, {:rate_limited, _message} = refusal} ->
        Flash.error(IntegrationProviders.connection_test_refusal_message(refusal))

      {:error, :unattributable} ->
        Flash.error(IntegrationProviders.connection_test_refusal_message(:unattributable))

      # Covers both a bare message and a provider's tagged `{tag, message}`;
      # the tag drives field mapping, never the copy shown here.
      {:error, reason} ->
        Flash.error(IntegrationProviders.connection_test_error_message(reason))
    end

    {:noreply, assign(socket, :testing_connection, nil)}
  end

  def handle_async(:test_connection, {:exit, reason}, socket) do
    Flash.error(
      dgettext("dashboard_video", "Connection test failed unexpectedly: %{reason}",
        reason: inspect(reason)
      )
    )

    {:noreply, assign(socket, :testing_connection, nil)}
  end

  def handle_async({:connection_advisory, _integration_id}, result, socket) do
    if warning = connection_advisory_warning(result) do
      Flash.warning(warning)
    end

    {:noreply, socket}
  end

  @impl Phoenix.LiveComponent
  def render(assigns), do: ComponentView.settings(assigns)

  # Private functions

  defp reconnect(socket, user_id, integration) do
    case Video.oauth_reconnect_url(user_id, integration,
           session_token: socket.assigns.session_token
         ) do
      {:ok, url} ->
        {:noreply, redirect(socket, external: url)}

      {:error, :reauthentication_required} ->
        ConfirmIdentityComponent.request()
        {:noreply, socket}

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_video", "Failed to reconnect. Please try again."))
        {:noreply, socket}
    end
  end

  defp handle_create_result({:ok, integration}, _provider, socket) do
    notify_parent({:integration_added, :video})

    {:noreply,
     socket
     |> reset_form_state()
     |> assign(:show_picker, false)
     |> load_integrations()
     |> assign(:form_values, %{})
     |> announce_added(integration)}
  end

  # The form keeps what was entered, and is submitted again once confirmed.
  defp handle_create_result({:error, :reauthentication_required}, _provider, socket) do
    {:noreply,
     socket
     |> assign(:saving, false)
     |> ConfirmIdentityComponent.request(
       {"add_integration", %{"integration" => socket.assigns.form_values}}
     )}
  end

  defp handle_create_result({:error, %Ecto.Changeset{} = changeset}, _provider, socket) do
    base_error(socket, FormErrors.first(changeset, field_labels()))
  end

  defp handle_create_result({:error, {:total_reached, _kind} = refusal}, _provider, socket),
    do: base_error(socket, AccountTotals.message(refusal))

  # A provider with a single fixed host (kMeet) allows one active integration.
  defp handle_create_result({:error, :provider_already_connected}, _provider, socket) do
    base_error(
      socket,
      dgettext(
        "dashboard_video",
        "This provider is already connected. Deactivate or remove the existing integration before adding another."
      )
    )
  end

  # A Jitsi integration is keyed on its server URL, so the duplicate is that
  # server, active or not.
  defp handle_create_result({:error, :duplicate_integration}, "jitsi", socket) do
    base_error(
      socket,
      dgettext(
        "dashboard_video",
        "This server is already connected. Edit or remove the existing integration instead."
      )
    )
  end

  # A Nextcloud Talk integration is keyed on its server and login name, so the
  # duplicate is that account, active or not.
  defp handle_create_result({:error, :duplicate_integration}, "nextcloud_talk", socket) do
    base_error(
      socket,
      dgettext(
        "dashboard_video",
        "This Nextcloud account is already connected. Edit or remove the existing integration instead."
      )
    )
  end

  # The Jitsi and Nextcloud Talk providers' own validation words its messages
  # for the organiser, and they concern the credentials as often as the URL, so
  # they are shown for the whole form rather than under the URL field.
  defp handle_create_result({:error, message}, provider, socket)
       when provider in ["jitsi", "nextcloud_talk"] and is_binary(message) do
    base_error(socket, message)
  end

  # Whereby's form has no URL field to show an unreachable service under.
  defp handle_create_result({:error, {:unreachable, message}}, "whereby", socket),
    do: base_error(socket, message)

  defp handle_create_result({:error, :duplicate_integration}, _provider, socket) do
    base_error(
      socket,
      dgettext("dashboard_video", "A video integration with this configuration already exists")
    )
  end

  defp handle_create_result({:error, reason}, _provider, socket) do
    {:noreply,
     socket
     |> assign(:saving, false)
     |> assign(:form_errors, IntegrationProviders.reason_to_form_errors(reason))}
  end

  # The confirmation goes out at once, so it survives this component going
  # away before a probe finishes.
  defp announce_added(socket, integration) do
    Flash.info(dgettext("dashboard_video", "Video integration added successfully"))

    maybe_probe_connection(socket, integration)
  end

  # Advisory only. A Jitsi root path may legitimately answer with a redirect,
  # a 403 or an authentication wall, and a server that is briefly unreachable
  # is still worth keeping configured, so the probe can only add a warning,
  # never change the outcome of the save. It runs after the form has closed,
  # so a slow server never holds the dialog open, and each save gets its own
  # task name: a second `start_async/3` under the same name would drop the
  # first save's result.
  defp maybe_probe_connection(socket, %{provider: "jitsi"} = integration) do
    start_async(
      socket,
      {:connection_advisory, integration.id},
      Tasks.with_context(fn -> Video.probe_integration(integration, scope: :interactive) end)
    )
  end

  defp maybe_probe_connection(socket, _integration), do: socket

  defp connection_advisory_warning({:ok, {:ok, _message}}), do: nil

  # A refused probe never reached the server, so it says nothing about it.
  defp connection_advisory_warning({:ok, {:error, {:rate_limited, _message}}}), do: nil
  defp connection_advisory_warning({:ok, {:error, :unattributable}}), do: nil

  defp connection_advisory_warning(_failed) do
    dgettext(
      "dashboard_video",
      "Saved, but the server did not answer as expected. Check the URL, or use Test connection once it is reachable."
    )
  end

  # `submitted` is what the browser sent; `params` may also carry an app
  # password read from a copied calendar connection, so only `submitted` is ever
  # kept in the socket.
  defp create_from_form(socket, submitted, params) do
    metadata = DashboardHelpers.get_security_metadata(socket)

    case VideoInputValidation.validate_video_integration_form(params, metadata: metadata) do
      # The validated map is the whole set of fields the provider's form
      # accepts, so anything else the browser sent never reaches the context.
      {:ok, sanitized_params} ->
        provider = params["provider"] || socket.assigns.config_provider

        add_validated_integration(provider, sanitized_params, socket)

      {:error, validation_errors} ->
        {:noreply,
         socket
         |> assign(:form_errors, validation_errors)
         |> assign(:form_values, submitted)
         |> assign(:saving, false)}
    end
  end

  defp add_validated_integration(nil, _validated_params, socket) do
    base_error(socket, dgettext("dashboard_video", "Please select a provider"))
  end

  # The write budget is charged only once the form is known to be worth
  # submitting. Charging first meant an organiser correcting a typo paid a token
  # per correction, for attempts that were refused before this point and never
  # reached a provider, which is what the bucket meters.
  defp add_validated_integration(provider, validated_params, socket) do
    user_id = socket.assigns.current_user.id

    RateLimit.with_rate_limit(RateLimiter.check(:integration_write, user_id), socket, fn ->
      handle_create_result(
        Video.create_integration(
          user_id,
          provider,
          FormInput.to_atom_keys(validated_params),
          session_token: socket.assigns.session_token
        ),
        provider,
        assign(socket, :saving, true)
      )
    end)
  end

  defp copied_login_unavailable(socket) do
    assign(socket,
      form_errors: %{
        base: dgettext("dashboard_video", "That calendar connection is no longer available.")
      },
      copied_nextcloud_login: nil
    )
  end

  defp nextcloud_calendars(socket, :nextcloud_talk),
    do: Calendar.nextcloud_logins(socket.assigns.current_user.id)

  defp nextcloud_calendars(_socket, _provider), do: []

  # A copied login carries its app password only from here to the save: it is
  # read from the calendar integration at submit time and never kept in the
  # socket or sent to the browser. A password typed into the form wins, and a
  # server or login name changed since the copy gets no password at all, so
  # the calendar's password only ever goes to the account it belongs to.
  #
  # A calendar connection deleted or deactivated since the copy is reported as
  # such, rather than as a missing app password the organiser never had to type.
  defp with_copied_app_password(
         %{"provider" => "nextcloud_talk"} = submitted,
         %{id: calendar_id},
         user_id
       ) do
    with true <- blank?(submitted["client_secret"]),
         {:ok, login} <- Calendar.nextcloud_login(calendar_id, user_id) do
      if FormInput.copied_login_applies?(login, submitted),
        do: {:ok, Map.put(submitted, "client_secret", login.password)},
        else: {:ok, submitted}
    else
      false -> {:ok, submitted}
      {:error, :not_found} -> {:error, :copied_login_unavailable}
    end
  end

  defp with_copied_app_password(submitted, _copied_login, _user_id), do: {:ok, submitted}

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  defp load_integrations(socket) do
    user_id = socket.assigns.current_user.id
    integrations = Video.list_integrations(user_id)

    health_states = HealthCheck.health_states_for_user(user_id).video

    socket
    |> assign(:integrations, integrations)
    |> assign(:health_states, health_states)
  end

  defp reset_form_state(socket) do
    assign(socket,
      config_provider: nil,
      form_errors: %{},
      saving: false,
      copied_nextcloud_login: nil
    )
  end

  defp initiate_oauth(socket, provider) do
    user_id = socket.assigns.current_user.id

    case Video.oauth_authorization_url(user_id, provider,
           session_token: socket.assigns.session_token
         ) do
      {:ok, url} ->
        notify_parent({:external_redirect, url})
        {:noreply, socket}

      {:error, :reauthentication_required} ->
        {:noreply,
         ConfirmIdentityComponent.request(
           socket,
           {"setup_provider", %{"provider" => Atom.to_string(provider)}}
         )}

      {:error, error_message} ->
        Flash.error(error_message)
        {:noreply, socket}
    end
  end

  defp notify_parent(msg), do: send(self(), msg)

  # The write budget is charged before the id is read, so a malformed id still
  # costs a token, exactly as a well-formed one does.
  defp with_integration_write(socket, id, fun) do
    user_id = socket.assigns.current_user.id

    RateLimit.with_rate_limit(RateLimiter.check(:integration_write, user_id), socket, fn ->
      case FormInput.integration_id(id) do
        nil -> {:noreply, socket}
        integration_id -> fun.(user_id, integration_id)
      end
    end)
  end

  # Shown for the whole form rather than under one field.
  defp base_error(socket, message) do
    {:noreply, assign(socket, form_errors: %{base: message}, saving: false)}
  end

  defp get_provider_name(socket, id) do
    case Enum.find(socket.assigns.integrations, &(&1.id == id)) do
      nil -> ""
      integration -> integration.provider
    end
  end

  # Shown as one notice away from the fields, so a refused field is named.
  defp field_labels do
    %{
      base_url: dgettext("dashboard_video", "Server URL"),
      api_key: dgettext("dashboard_video", "API Key")
    }
  end
end
