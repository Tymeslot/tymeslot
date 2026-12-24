defmodule TymeslotWeb.Dashboard.CalendarSettings.ConfigViewComponent do
  @moduledoc """
  LiveComponent that owns the provider-setup screen of the calendar
  settings dashboard: filling the credentials form, discovering
  calendars, and creating the integration.

  Mounted by `CalendarSettingsComponent` whenever the user picks a
  provider card. On success or cancel, it asks the parent to switch
  back to the providers list via `send_update/2`.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.DisplayHelpers
  alias Tymeslot.Integrations.Calendar.Exchange.Creation, as: ExchangeCreation
  alias Tymeslot.Integrations.Calendar.InputValidation, as: CalendarInputValidation
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Utils.SanitizeMerge
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Dashboard.CalendarSettings.Components
  alias TymeslotWeb.Dashboard.CalendarSettingsComponent
  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Helpers.IntegrationProviders
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.FormValidationHelpers

  require Logger

  @caldav_providers ProviderConfig.caldav_based_providers()

  # Every provider whose setup this component drives. Exchange is listed
  # alongside the CalDAV family because both fill an in-app credentials form,
  # not because it speaks CalDAV: it is deliberately absent from
  # `@caldav_providers`, which still gates everything CalDAV-shaped below.
  @form_providers @caldav_providers ++ ProviderConfig.ews_providers()
  @parent_component_id "calendar-settings"

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok, reset_form_state(socket)}
  end

  @impl Phoenix.LiveComponent
  def update(%{selected_provider: provider} = assigns, socket) do
    socket =
      if Map.get(socket.assigns, :selected_provider) != provider do
        socket |> assign(assigns) |> reset_form_state()
      else
        assign(socket, assigns)
      end

    {:ok, socket}
  end

  def update(%{identity_confirmed: confirmed?}, socket) do
    hide_picker(false)
    ConfirmIdentityComponent.resume(socket, confirmed?, &handle_event/3)
  end

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl Phoenix.LiveComponent
  def handle_event("back_to_providers", _params, socket) do
    back_to_grid()
    {:noreply, reset_form_state(socket)}
  end

  def handle_event("validate_field", %{"field" => field} = params, socket) do
    value = Map.get(params, "value", Map.get(socket.assigns.form_values, field, ""))
    form_values = Map.put(socket.assigns.form_values, field, value)
    socket = assign(socket, :form_values, form_values)

    field_atom =
      case field do
        "name" -> :name
        "url" -> :url
        "username" -> :username
        "password" -> :password
        "mailbox" -> :mailbox
        "delegated_mailboxes" -> :delegated_mailboxes
        _other -> nil
      end

    if field_atom do
      if String.trim(to_string(value)) == "" do
        {:noreply,
         assign(
           socket,
           :form_errors,
           FormValidationHelpers.delete_field_error(socket.assigns.form_errors, field_atom)
         )}
      else
        case CalendarInputValidation.validate_single_field(field_atom, value,
               metadata: socket.assigns.security_metadata
             ) do
          {:ok, _result} ->
            {:noreply,
             assign(
               socket,
               :form_errors,
               FormValidationHelpers.delete_field_error(socket.assigns.form_errors, field_atom)
             )}

          {:error, error} ->
            {:noreply,
             assign(
               socket,
               :form_errors,
               Map.put(socket.assigns.form_errors, field_atom, error)
             )}
        end
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("track_form_change", %{"integration" => params}, socket) do
    {:noreply, assign(socket, :form_values, params)}
  end

  def handle_event("discover_calendars", %{"integration" => params}, socket) do
    provider = normalize_provider(params["provider"] || socket.assigns.selected_provider)

    socket =
      socket
      |> assign(:is_saving, true)
      |> assign(:form_values, params)
      |> assign(:form_errors, %{})

    case CalendarInputValidation.validate_calendar_discovery(params,
           metadata: socket.assigns.security_metadata,
           provider: provider
         ) do
      {:error, validation_errors} ->
        {:noreply, assign(socket, form_errors: validation_errors, is_saving: false)}

      {:ok, sanitized_params} ->
        # No rate-limit check here: `DiscoveryService` is the single choke point
        # and charges the actor itself. Checking again here would consume a
        # second token for one click, halving the effective budget while still
        # reporting the full limit in the error message.
        do_discover_calendars(provider, sanitized_params, socket)
    end
  end

  # No write-limit check here, and that is not an omission: the creation entry
  # points charge it themselves, immediately after their own form validation
  # (`Calendar.Creation.check_write_budget/1`). Charging here charged it before
  # validation, so every mistyped field cost a token for a submission that was
  # refused in-process and wrote nothing.
  def handle_event("add_subscription", %{"integration" => params} = event_params, socket) do
    user_id = socket.assigns.current_user.id
    opts = [metadata: socket.assigns.security_metadata, session_token: session_token(socket)]

    socket =
      socket
      |> assign(
        is_saving: true,
        form_values: params,
        submitted: {"add_subscription", event_params}
      )
      |> start_async(
        :create_subscription,
        Tasks.with_context(fn ->
          Calendar.create_subscription_with_validation(user_id, params, opts)
        end)
      )

    {:noreply, socket}
  end

  def handle_event("add_integration", %{"integration" => params} = full_params, socket) do
    user_id = socket.assigns.current_user.id

    socket =
      assign(socket,
        is_saving: true,
        form_values: params,
        submitted: {"add_integration", full_params}
      )

    result =
      create_integration(
        normalize_provider(params["provider"] || socket.assigns.selected_provider),
        user_id,
        params,
        full_params,
        socket
      )

    handle_create_integration_result(result, socket)
  end

  # Exchange goes through its own creation entry point, so the CalDAV-shaped
  # `prepare_selection_params/2` is not used: it returns `calendar_paths`,
  # which an EWS integration has no place for, and the mailbox and TLS fields
  # it knows nothing about have to travel with the same params. The selection
  # is resolved to the discovered entries by `FolderId` here instead.
  defp create_integration(:exchange, user_id, params, full_params, socket) do
    selected =
      full_params
      |> Map.get("selected_calendars", [])
      |> List.wrap()
      |> MapSet.new()

    calendar_list =
      Enum.filter(socket.assigns.discovered_calendars, &MapSet.member?(selected, &1.id))

    Calendar.create_exchange_with_validation(
      user_id,
      Map.put(params, "calendar_list", calendar_list),
      metadata: socket.assigns.security_metadata,
      session_token: session_token(socket)
    )
  end

  # A browser sends no list when every box is unticked, and the context reads
  # a missing list as "all calendars", so an empty choice is refused here.
  defp create_integration(provider, user_id, params, full_params, socket) do
    case {Map.get(full_params, "selected_calendars"), socket.assigns.discovered_calendars} do
      {[_first | _rest] = calendars, discovered} ->
        selection = Calendar.prepare_selection_params(calendars, discovered)
        create_caldav(provider, user_id, SanitizeMerge.merge(params, selection), socket)

      {_none_ticked, [_first | _rest]} ->
        {:error, {:form_errors, %{generic: [no_calendar_ticked_message()]}}}

      {_no_list, _nothing_discovered} ->
        create_caldav(provider, user_id, params, socket)
    end
  end

  # The provider sent is the normalised one, never the raw form value, so the
  # context decides on a provider this form actually offers.
  defp create_caldav(provider, user_id, params, socket) do
    Calendar.create_integration_with_validation(
      user_id,
      Map.put(params, "provider", Atom.to_string(provider)),
      metadata: socket.assigns.security_metadata,
      session_token: session_token(socket)
    )
  end

  defp no_calendar_ticked_message,
    do: dgettext("dashboard_calendar_providers", "Please select at least one calendar to sync.")

  # The feed probe behind `add_subscription` can take up to a few network
  # round trips, so it runs off the socket's process via `start_async/3`
  # rather than blocking `handle_event/3`: `is_saving` renders immediately
  # and the LiveView stays responsive while it waits.
  @impl Phoenix.LiveComponent
  def handle_async(:create_subscription, {:ok, result}, socket) do
    handle_create_integration_result(result, socket)
  end

  def handle_async(:create_subscription, {:exit, reason}, socket) do
    Logger.error("Calendar subscription creation task crashed", reason: LogFormat.reason(reason))

    {:noreply,
     assign(socket,
       form_errors: %{
         generic: [
           dgettext("dashboard_calendar_settings", "Something went wrong. Please try again.")
         ]
       },
       is_saving: false
     )}
  end

  def handle_async(:discover_calendars, {:ok, result}, socket) do
    apply_discovery_result(result, socket)
  end

  def handle_async(:discover_calendars, {:exit, reason}, socket) do
    Logger.error("Calendar discovery task crashed", reason: LogFormat.reason(reason))

    {:noreply,
     assign(socket,
       form_errors: %{
         discovery:
           dgettext("dashboard_calendar_settings", "Something went wrong. Please try again.")
       },
       is_saving: false
     )}
  end

  defp handle_create_integration_result({:ok, _integration}, socket) do
    send(self(), {:integration_added, :calendar})
    Flash.info(dgettext("dashboard_calendar_settings", "Calendar integration added successfully"))
    close_modal()

    # Stays on the integrations tab on purpose: this is a settings context, and
    # the organiser usually has more to do here (pick which calendars sync,
    # rename the account, add a second one). The OAuth return path is the one
    # that lands on the calendar, since that flow already left the app.
    {:noreply, reset_form_state(socket)}
  end

  defp handle_create_integration_result({:error, :duplicate_integration}, socket) do
    {:noreply,
     assign(socket,
       form_errors: %{
         generic: [
           dgettext(
             "dashboard_calendar_settings",
             "A calendar integration with this configuration already exists"
           )
         ]
       },
       is_saving: false
     )}
  end

  defp handle_create_integration_result({:error, {:total_reached, _kind} = refusal}, socket) do
    {:noreply,
     assign(socket, form_errors: %{generic: [AccountTotals.message(refusal)]}, is_saving: false)}
  end

  defp handle_create_integration_result({:error, {:form_errors, errors}}, socket) do
    {:noreply, assign(socket, form_errors: errors, is_saving: false)}
  end

  defp handle_create_integration_result({:error, {:changeset, changeset}}, socket) do
    {:noreply,
     assign(socket,
       form_errors: %{generic: [FormErrors.first(changeset, field_labels())]},
       is_saving: false
     )}
  end

  # `Calendar.create_integration_with_validation/3` widens to a tagged
  # `ConnectionProbe` refusal when the pre-validation connection probe itself
  # is rate-limited or unattributable; `connection_test_refusal_message/1` is
  # the one place that builds display copy for either tag.
  defp handle_create_integration_result({:error, {:rate_limited, _message} = refusal}, socket),
    do: refusal_result(refusal, socket)

  defp handle_create_integration_result({:error, :unattributable}, socket),
    do: refusal_result(:unattributable, socket)

  # The form keeps what was entered, and is submitted again once confirmed.
  defp handle_create_integration_result({:error, :reauthentication_required}, socket) do
    hide_picker(true)

    {:noreply,
     socket
     |> assign(is_saving: false)
     |> ConfirmIdentityComponent.request(socket.assigns.submitted)}
  end

  defp session_token(socket), do: socket.assigns[:session_token]

  defp refusal_result(refusal, socket) do
    {:noreply,
     assign(socket,
       form_errors: %{generic: [IntegrationProviders.connection_test_refusal_message(refusal)]},
       is_saving: false
     )}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div>
      <Components.config_view
        selected_provider={@selected_provider}
        myself={@myself}
        form_errors={@form_errors}
        form_values={@form_values}
        discovered_calendars={@discovered_calendars}
        show_calendar_selection={@show_calendar_selection}
        discovery_credentials={@discovery_credentials}
        is_saving={@is_saving}
      />
    </div>
    """
  end

  # Exchange collects a mailbox address, and the other people's mailboxes the
  # login can open, that the CalDAV discovery validator knows nothing about.
  # They are checked here rather than at creation so a mistyped address is
  # reported on the form the user is looking at, not after they have already
  # chosen calendars on the next step.
  defp do_discover_calendars(:exchange, sanitized_params, socket) do
    form_values = socket.assigns.form_values

    with {:ok, _mailbox} <- exchange_field(socket, :mailbox, form_values["mailbox"]),
         {:ok, delegated} <-
           exchange_field(socket, :delegated_mailboxes, form_values["delegated_mailboxes"]) do
      discover(:exchange, sanitized_params, socket,
        verify_ssl: ExchangeCreation.verify_ssl?(form_values),
        delegated_mailboxes: delegated
      )
    else
      {:error, field, error} ->
        {:noreply,
         socket
         |> assign(:form_errors, Map.put(socket.assigns.form_errors, field, error))
         |> assign(:is_saving, false)}
    end
  end

  defp do_discover_calendars(provider, sanitized_params, socket) do
    discover(provider, sanitized_params, socket, [])
  end

  # Discovery makes several PROPFIND or EWS round trips, each allowed up to
  # its own timeout, so it runs off the socket's process: the form keeps
  # answering events and shows `is_saving` while it waits. A discovery still
  # running is cancelled first, so a second submission's result is the one
  # applied and the first stops talking to the server. Leaving the form
  # removes this component, and LiveView cancels a removed component's tasks.
  defp discover(provider, sanitized_params, socket, opts) do
    user_id = socket.assigns.current_user.id
    url = sanitized_params["url"]
    username = sanitized_params["username"]
    password = sanitized_params["password"]

    {:noreply,
     socket
     |> cancel_async(:discover_calendars)
     |> start_async(
       :discover_calendars,
       Tasks.with_context(fn ->
         Calendar.discover_and_filter_calendars(provider, url, username, password, user_id, opts)
       end)
     )}
  end

  defp apply_discovery_result(
         {:ok, %{calendars: calendars, discovery_credentials: credentials}},
         socket
       ) do
    {:noreply,
     assign(socket,
       discovered_calendars: calendars,
       discovery_credentials: credentials,
       show_calendar_selection: true,
       is_saving: false
     )}
  end

  # Names the mailbox it could not open, so it is shown on that list.
  defp apply_discovery_result({:error, {:delegated_mailbox, message}}, socket) do
    {:noreply, assign(socket, form_errors: %{delegated_mailboxes: message}, is_saving: false)}
  end

  defp apply_discovery_result({:error, reason}, socket) do
    {:noreply,
     assign(socket,
       form_errors: %{discovery: DisplayHelpers.normalize_discovery_error(reason)},
       is_saving: false
     )}
  end

  defp exchange_field(socket, field, value) do
    case CalendarInputValidation.validate_single_field(field, value,
           metadata: socket.assigns.security_metadata
         ) do
      {:ok, sanitized} -> {:ok, sanitized}
      {:error, error} -> {:error, field, error}
    end
  end

  # Cancel: return to the picker grid but keep the modal open.
  defp back_to_grid do
    send_update(CalendarSettingsComponent, id: @parent_component_id, selected_provider: nil)
  end

  # The picker this form sits in steps aside while the confirmation is open.
  defp hide_picker(hidden?),
    do: send_update(CalendarSettingsComponent, id: @parent_component_id, picker_hidden: hidden?)

  # Success: close the whole picker modal.
  defp close_modal do
    send_update(CalendarSettingsComponent,
      id: @parent_component_id,
      selected_provider: nil,
      show_picker: false
    )
  end

  defp reset_form_state(socket) do
    assign(socket,
      form_values: %{},
      form_errors: %{},
      discovered_calendars: [],
      show_calendar_selection: false,
      discovery_credentials: %{},
      is_saving: false,
      submitted: nil,
      awaiting_identity: nil
    )
  end

  defp normalize_provider(p) when p in @form_providers, do: p

  # Matching the string against the known providers avoids converting arbitrary
  # user input to an atom at all, so there is no ArgumentError to rescue.
  defp normalize_provider(p) when is_binary(p) do
    Enum.find(@form_providers, :caldav, &(Atom.to_string(&1) == p))
  end

  defp normalize_provider(_other_provider), do: :caldav

  # The generic error sits above the form, away from its field, so the
  # field is named.
  defp field_labels do
    %{
      name: dgettext("dashboard_calendar_providers", "Name"),
      base_url: dgettext("dashboard_calendar_providers", "Server URL"),
      username: dgettext("dashboard_calendar_providers", "Username"),
      password: dgettext("dashboard_calendar_providers", "Password"),
      delegated_mailboxes: dgettext("dashboard_calendar_providers", "Other people's mailboxes")
    }
  end
end
