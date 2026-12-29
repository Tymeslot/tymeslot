defmodule TymeslotWeb.Components.Dashboard.Integrations.Calendar.CaldavReconnectModal do
  @moduledoc """
  Modal for reconnecting an existing CalDAV-family calendar integration.
  See `Tymeslot.Integrations.Calendar.Reconnection`.

  The modal owns its own state: open/closed, phase, form values, the
  discovery payload, and the submission flag. The parent
  `CalendarSettingsComponent` opens it by pushing the integration to
  reconnect via `send_update/2`:

      send_update(CaldavReconnectModal,
        id: "caldav-reconnect-modal",
        integration_to_reconnect: integration
      )

  Two phases:
  - `:credentials` — user enters URL, username, and password.
  - `:calendar_selection` — user confirms which calendars to sync.
    Previously selected calendars are pre-ticked.

  Both phases need a recent sign-in (`Tymeslot.Auth.RecentAuth`), so the
  browser's session token, from the `session_token` assign, goes with each.
  A refusal keeps what was entered and hands over to
  `ConfirmIdentityComponent.request/2`, which carries on once confirmed.

  The first phase waits for the calendar server in a `start_async` task. The
  component stays mounted while its dialog is closed, so LiveView would not
  stop that task: closing the dialog, opening it for another calendar and
  checking again each cancel it.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.DisplayHelpers
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Reconnection
  alias Tymeslot.Utils.UriUtils

  alias TymeslotWeb.Components.Dashboard.Integrations.Calendar.SharedFormComponents,
    as: SharedForm

  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Components.Dashboard.Integrations.Shared.UIComponents
  alias TymeslotWeb.Dashboard.CalendarSettingsComponent
  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.FormValidationHelpers

  @parent_component_id "calendar-settings"

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok, reset_state(socket)}
  end

  @impl Phoenix.LiveComponent
  def update(%{identity_confirmed: confirmed?}, socket),
    do: ConfirmIdentityComponent.resume(socket, confirmed?, &handle_event/3)

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl Phoenix.LiveComponent
  def handle_event("show_reconnect", %{"id" => id}, socket) do
    user_id = socket.assigns.current_user.id

    with {:ok, int_id} <- parse_int(id),
         {:ok, integration} <- Calendar.get_stored_integration(int_id, user_id),
         true <-
           ConfirmIdentityComponent.recent_or_request(socket) do
      {:noreply, socket |> cancel_async(:check_credentials) |> open_with_integration(integration)}
    else
      false ->
        {:noreply, socket}

      :error ->
        Flash.error(dgettext("dashboard_calendar_providers", "Invalid calendar ID"))
        {:noreply, socket}

      {:error, :not_found} ->
        Flash.error(dgettext("dashboard_calendar_providers", "Integration not found"))
        {:noreply, socket}
    end
  end

  def handle_event("close_reconnect_modal", _params, socket) do
    {:noreply, socket |> cancel_async(:check_credentials) |> reset_state()}
  end

  # The check talks to the calendar server, which can take as long as its
  # client allows, once more per delegated mailbox, so it runs off this process.
  # What was typed is kept meanwhile, for an error to show it again and for
  # an identity check to repeat it.
  def handle_event("reconnect_caldav_discover", %{"reconnect" => params}, socket) do
    user_id = socket.assigns.current_user.id
    integration_id = socket.assigns.integration.id
    opts = [session_token: socket.assigns[:session_token]]

    {:noreply,
     socket
     |> cancel_async(:check_credentials)
     |> assign(form_values: params, form_errors: %{}, is_submitting: true)
     |> start_async(
       :check_credentials,
       Tasks.with_context(fn ->
         Reconnection.reconnect_for_user(user_id, integration_id, params, opts)
       end)
     )}
  end

  def handle_event("reconnect_caldav_submit", _params, socket)
      when is_nil(socket.assigns.discovery_payload) do
    Flash.error(
      dgettext(
        "dashboard_calendar_providers",
        "Session expired. Please start the reconnect process again."
      )
    )

    {:noreply, reset_state(socket)}
  end

  def handle_event("reconnect_caldav_submit", params, socket) do
    integration = socket.assigns.integration
    user_id = socket.assigns.current_user.id
    payload = socket.assigns.discovery_payload
    selected_paths = params |> Map.get("selected_paths", []) |> List.wrap()
    socket = assign(socket, :is_submitting, true)

    case Reconnection.finalise_for_user(
           user_id,
           integration.id,
           %{payload: payload, selected_paths: selected_paths},
           session_token: socket.assigns[:session_token]
         ) do
      {:error, :reauthentication_required} ->
        {:noreply,
         socket
         |> assign(is_submitting: false, selected_paths: selected_paths)
         |> ConfirmIdentityComponent.request({"reconnect_caldav_submit", params})}

      {:ok, _updated} ->
        send(self(), {:integration_updated, :calendar})
        send_update(CalendarSettingsComponent, id: @parent_component_id)
        Flash.info(dgettext("dashboard_calendar_providers", "Calendar reconnected"))
        {:noreply, reset_state(socket)}

      {:error, :no_calendars_selected} ->
        {:noreply,
         socket
         |> assign(:form_errors, %{
           generic: [
             dgettext(
               "dashboard_calendar_providers",
               "Please select at least one calendar to sync."
             )
           ]
         })
         |> assign(:is_submitting, false)}

      {:error, :not_found} ->
        Flash.error(dgettext("dashboard_calendar_providers", "Integration not found"))
        {:noreply, reset_state(socket)}

      {:error, {:changeset, cs}} ->
        Flash.error(
          dgettext("dashboard_calendar_providers", "Could not save: %{reason}",
            reason: FormErrors.first(cs, field_labels())
          )
        )

        {:noreply, assign(socket, :is_submitting, false)}
    end
  end

  # A check that answered just before it was cancelled still delivers its
  # result. Nothing waits for one once the dialog was closed or opened for
  # another calendar, whose connection it must not reach.
  @impl Phoenix.LiveComponent
  def handle_async(:check_credentials, _result, %{assigns: %{is_submitting: false}} = socket),
    do: {:noreply, socket}

  def handle_async(:check_credentials, {:ok, result}, socket),
    do: {:noreply, apply_check(result, assign(socket, :is_submitting, false))}

  def handle_async(:check_credentials, {:exit, reason}, socket) do
    Logger.error("Calendar reconnection task crashed", reason: LogFormat.reason(reason))

    {:noreply,
     assign(socket,
       form_errors: %{
         generic: [
           dgettext("dashboard_calendar_providers", "Something went wrong. Please try again.")
         ]
       },
       is_submitting: false
     )}
  end

  defp apply_check({:ok, :needs_calendar_selection, payload}, socket),
    do: open_selection(socket, socket.assigns.integration, payload)

  defp apply_check({:error, :reauthentication_required}, socket) do
    ConfirmIdentityComponent.request(
      socket,
      {"reconnect_caldav_discover", %{"reconnect" => socket.assigns.form_values}}
    )
  end

  defp apply_check({:error, :not_found}, socket) do
    Flash.error(dgettext("dashboard_calendar_providers", "Integration not found"))
    reset_state(socket)
  end

  # A server that could not be reached is a question about its address, so the
  # message belongs on that field, unless the provider fixes the address.
  defp apply_check({:error, {category, message}}, %{assigns: %{locked_url: nil}} = socket)
       when category in [:network, :timeout] do
    socket
    |> assign(:form_errors, %{url: [message]})
    |> push_event("focus", %{id: "reconnect_url"})
  end

  defp apply_check({:error, reason}, socket),
    do: assign(socket, :form_errors, %{generic: [check_error(reason, socket)]})

  defp check_error(:invalid_credentials, _socket),
    do: dgettext("dashboard_calendar_providers", "Could not sign in with those credentials")

  defp check_error({category, message}, _socket) when category in [:network, :timeout],
    do: message

  defp check_error(reason, _socket) when is_binary(reason), do: reason

  defp check_error(reason, socket),
    do: DisplayHelpers.connection_error_message(reason, socket.assigns.integration.provider)

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.modal
        :if={@show and is_nil(@awaiting_identity)}
        id={"#{@id}-modal"}
        show={true}
        on_cancel={JS.push("close_reconnect_modal", target: @myself)}
        size={:medium}
      >
        <:header>
          {dgettext("dashboard_calendar_providers", "Reconnect %{name}", name: @integration.name)}
        </:header>

        <%= case @phase do %>
          <% :credentials -> %>
            <.credentials_form
              provider={@integration.provider}
              form_values={@form_values}
              form_errors={@form_errors}
              is_submitting={@is_submitting}
              target={@myself}
              locked_url={@locked_url}
            />
          <% :calendar_selection -> %>
            <.calendar_selection
              payload={@discovery_payload}
              provider={@integration.provider}
              selected_paths={@selected_paths}
              booking_paths={@booking_paths}
              form_errors={@form_errors}
              is_submitting={@is_submitting}
              target={@myself}
            />
        <% end %>
      </.modal>
    </div>
    """
  end

  attr :provider, :string, required: true
  attr :form_values, :map, required: true
  attr :form_errors, :map, required: true
  attr :is_submitting, :boolean, required: true
  attr :target, :any, required: true
  attr :locked_url, :map, default: nil

  defp credentials_form(assigns) do
    ~H"""
    <form
      id="caldav-reconnect-credentials-form"
      phx-submit="reconnect_caldav_discover"
      phx-target={@target}
      class="space-y-5"
      novalidate
    >
      <p class="text-sm text-tymeslot-500">
        {dgettext(
          "dashboard_calendar_providers",
          "Confirm or update the server URL and credentials for this integration. You'll be able to review and adjust the synced calendars on the next step."
        )}
      </p>

      <SharedForm.app_password_hint provider={@provider} reconnecting />

      <%= if @locked_url do %>
        <SharedForm.locked_url_field
          value={@locked_url.url}
          tooltip={@locked_url.tooltip}
          name="reconnect[url]"
        />
      <% else %>
        <.input
          id="reconnect_url"
          name="reconnect[url]"
          type="url"
          label={dgettext("dashboard_calendar_providers", "Server URL")}
          value={@form_values["url"]}
          required
          icon="hero-globe-alt"
          errors={FormValidationHelpers.field_errors(@form_errors, :url)}
          {UIComponents.server_url_attrs()}
        />
      <% end %>

      <.input
        id="reconnect_username"
        name="reconnect[username]"
        type="text"
        label={dgettext("dashboard_calendar_providers", "Username")}
        value={@form_values["username"]}
        required
        icon="hero-user"
        errors={FormValidationHelpers.field_errors(@form_errors, :username)}
      />

      <.input
        id="reconnect_password"
        name="reconnect[password]"
        type="password"
        label={SharedForm.password_label(@provider)}
        value={@form_values["password"]}
        required
        icon="hero-lock-closed"
        errors={FormValidationHelpers.field_errors(@form_errors, :password)}
      />

      <%= if error = form_level_error(@form_errors) do %>
        <div class="brand-card p-3 bg-red-50/50 border border-red-200/50">
          <p class="text-sm text-red-600 flex items-center">
            <.icon name="hero-exclamation-circle-solid" class="w-4 h-4 mr-2 shrink-0" />
            {error}
          </p>
        </div>
      <% end %>

      <div class="flex justify-end gap-3 pt-4 border-t border-turquoise-200/30">
        <.action_button
          variant={:secondary}
          phx-click={JS.push("close_reconnect_modal", target: @target)}
        >
          {dgettext("dashboard_calendar_providers", "Cancel")}
        </.action_button>
        <.loading_button
          variant={:primary}
          type="submit"
          loading={@is_submitting}
          loading_text={dgettext("dashboard_calendar_providers", "Testing...")}
        >
          {dgettext("dashboard_calendar_providers", "Reconnect")}
        </.loading_button>
      </div>
    </form>
    """
  end

  attr :payload, :map, required: true

  attr :provider, :string,
    required: true,
    doc: "the integration's provider; an Exchange path is a server id, so it is not shown"

  attr :selected_paths, :list, required: true

  attr :booking_paths, :list,
    required: true,
    doc: "paths of the calendars bookings go to, which stay ticked and blocking"

  attr :form_errors, :map, required: true
  attr :is_submitting, :boolean, required: true
  attr :target, :any, required: true

  defp calendar_selection(assigns) do
    ~H"""
    <form
      id="caldav-reconnect-calendars-form"
      phx-submit="reconnect_caldav_submit"
      phx-target={@target}
      class="space-y-5"
    >
      <p class="text-sm text-tymeslot-500">
        {dgettext(
          "dashboard_calendar_providers",
          "Select the calendars you want to sync for availability checks. Calendars you previously synced are already ticked - untick to stop syncing them, or tick new calendars to add them."
        )}
      </p>

      <%= if error = form_level_error(@form_errors) do %>
        <div class="brand-card p-3 bg-red-50/50 border border-red-200/50">
          <p class="text-sm text-red-600 flex items-center">
            <.icon name="hero-exclamation-circle-solid" class="w-4 h-4 mr-2 shrink-0" />
            {error}
          </p>
        </div>
      <% end %>

      <div class="space-y-3">
        <h4 class="label">{dgettext("dashboard_calendar_providers", "Select calendars to sync:")}</h4>
        <div class="brand-card">
          <%= if @payload.calendars == [] do %>
            <p class="text-sm text-tymeslot-500">
              {dgettext(
                "dashboard_calendar_providers",
                "No calendars were discovered. Double-check your credentials or try again."
              )}
            </p>
          <% else %>
            <%= for calendar <- @payload.calendars do %>
              <% path = calendar.path %>
              <% name = DisplayHelpers.extract_calendar_display_name(calendar) %>
              <% booking? = booking_path?(path, @booking_paths) %>
              <div class="flex items-center space-x-3 p-3 rounded-token-lg hover:bg-white/20 transition-colors">
                <%!-- A disabled box is not submitted; the hidden input sends its path. --%>
                <input :if={booking?} type="hidden" name="selected_paths[]" value={path} />
                <.input
                  type="checkbox"
                  name="selected_paths[]"
                  value={path}
                  checked={booking? or path in @selected_paths}
                  disabled={booking?}
                  id={"reconnect-calendar-#{String.replace(path, "/", "-")}"}
                />
                <label
                  for={"reconnect-calendar-#{String.replace(path, "/", "-")}"}
                  class="flex-1 cursor-pointer"
                >
                  <div class="font-semibold text-tymeslot-800">{name}</div>
                  <div :if={!ProviderConfig.ews?(@provider)} class="text-sm text-tymeslot-600">
                    {path}
                  </div>
                  <div :if={booking?} class="text-token-xs text-tymeslot-500">
                    {dgettext(
                      "dashboard_calendar_providers",
                      "Your booking calendar always blocks your availability."
                    )}
                  </div>
                </label>
              </div>
            <% end %>
          <% end %>
        </div>
      </div>

      <div class="flex justify-end gap-3 pt-4 border-t border-turquoise-200/30">
        <.action_button
          variant={:secondary}
          phx-click={JS.push("close_reconnect_modal", target: @target)}
        >
          {dgettext("dashboard_calendar_providers", "Cancel")}
        </.action_button>
        <.loading_button
          variant={:primary}
          type="submit"
          loading={@is_submitting}
          loading_text={dgettext("dashboard_calendar_providers", "Saving...")}
        >
          {dgettext("dashboard_calendar_providers", "Save selection")}
        </.loading_button>
      </div>
    </form>
    """
  end

  defp open_with_integration(socket, integration) do
    socket
    |> assign(:show, true)
    |> assign(:integration, integration)
    |> assign(:locked_url, ProviderConfig.locked_url_for(integration.provider))
    |> assign(:phase, :credentials)
    |> assign(:form_errors, %{})
    |> assign(:form_values, %{
      "url" => integration.base_url || "",
      "username" => integration.username || "",
      "password" => ""
    })
    |> assign(:discovery_payload, nil)
    |> assign(:selected_paths, [])
    |> assign(:booking_paths, [])
    |> assign(:is_submitting, false)
  end

  defp reset_state(socket) do
    socket
    |> assign(:show, false)
    |> assign(:awaiting_identity, nil)
    |> assign(:integration, nil)
    |> assign(:locked_url, nil)
    |> assign(:phase, :credentials)
    |> assign(:form_values, %{})
    |> assign(:form_errors, %{})
    |> assign(:discovery_payload, nil)
    |> assign(:selected_paths, [])
    |> assign(:booking_paths, [])
    |> assign(:is_submitting, false)
  end

  # The calendars synced so far come up ticked, and the ones bookings go to
  # ticked and locked.
  defp open_selection(socket, integration, payload) do
    booking_paths =
      socket.assigns.current_user.id
      |> Calendar.booking_calendars_by_integration([integration])
      |> Map.fetch!(integration.id)
      |> Map.fetch!(:ids)

    assign(socket,
      phase: :calendar_selection,
      discovery_payload: payload,
      selected_paths: Reconnection.selected_paths(integration),
      booking_paths: booking_paths,
      form_errors: %{},
      is_submitting: false
    )
  end

  # The same id matcher the context holds booking calendars by.
  defp booking_path?(path, booking_paths),
    do: Enum.any?(booking_paths, &UriUtils.uri_safe_match?(&1, path))

  defp parse_int(id) when is_integer(id), do: {:ok, id}

  defp parse_int(id) when is_binary(id) do
    case Integer.parse(id) do
      {i, ""} -> {:ok, i}
      _other -> :error
    end
  end

  defp parse_int(_arg), do: :error

  defp form_level_error(form_errors) do
    [
      Map.get(form_errors, :discovery),
      Map.get(form_errors, :base),
      Map.get(form_errors, :generic)
    ]
    |> Enum.find(& &1)
    |> normalize_error_message()
  end

  defp normalize_error_message(nil), do: nil
  defp normalize_error_message([message | _rest]) when is_binary(message), do: message
  defp normalize_error_message(message) when is_binary(message), do: message

  defp normalize_error_message(_other),
    do: dgettext("dashboard_calendar_providers", "Something went wrong. Please try again.")

  # The flash is away from the form, so a refused field is named.
  defp field_labels do
    %{
      name: dgettext("dashboard_calendar_providers", "Name"),
      base_url: dgettext("dashboard_calendar_providers", "Server URL"),
      username: dgettext("dashboard_calendar_providers", "Username"),
      password: dgettext("dashboard_calendar_providers", "Password")
    }
  end
end
