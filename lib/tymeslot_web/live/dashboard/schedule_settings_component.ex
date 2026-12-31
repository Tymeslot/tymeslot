defmodule TymeslotWeb.Dashboard.ScheduleSettingsComponent do
  @moduledoc """
  LiveView component for managing user availability settings.

  A profile owns several named schedules, exactly one of which is the default.
  This component manages that set (create, rename, duplicate, set default,
  delete) and edits the selected schedule: its weekly pattern, breaks, date
  overrides, and the scheduling policy applied to every meeting type booked
  against it.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Ecto.Changeset

  alias Tymeslot.Availability.{
    AvailabilityActions,
    PolicyValidation,
    Schedules,
    WeeklySchedule
  }

  alias Tymeslot.Validation.Constraints
  alias TymeslotWeb.Components.Dashboard.Availability.{DeleteScheduleModal, ScheduleFormModal}
  alias TymeslotWeb.CustomInputModeHelper

  alias TymeslotWeb.Dashboard.Availability.{
    ExtraAvailabilityCard,
    ListComponent,
    PolicyCard,
    ScheduleSwitcher,
    TimeOffCard
  }

  alias TymeslotWeb.Dashboard.Availability.ListComponent.BreakHelpers
  alias TymeslotWeb.Helpers.FormErrors

  # The policy settings differ only in which schedule field they write, so the
  # handlers below route through one pair of helpers driven by these tables.
  @policy_events %{
    "update_buffer_before_minutes" => :buffer_before_minutes,
    "update_buffer_after_minutes" => :buffer_after_minutes,
    "update_advance_booking_days" => :advance_booking_days,
    "update_min_advance_hours" => :min_advance_hours
  }

  @policy_settings %{
    "buffer_before_minutes" => :buffer_before_minutes,
    "buffer_after_minutes" => :buffer_after_minutes,
    "advance_booking_days" => :advance_booking_days,
    "min_advance_hours" => :min_advance_hours
  }

  # Query-string key carrying the schedule the page is editing.
  @schedule_param "schedule"

  # Value seeded into the custom input when a field currently sitting on a
  # preset is switched into custom mode. The preset lists themselves are
  # `CustomInputModeHelper.presets/1`, the same table the card renders its tags
  # from, so this cannot fall out of step with what the user sees.
  @policy_custom_seed %{
    buffer_before_minutes: 45,
    buffer_after_minutes: 45,
    advance_booking_days: 120,
    min_advance_hours: 12
  }

  @impl Phoenix.LiveComponent
  @spec mount(Phoenix.LiveView.Socket.t()) :: {:ok, Phoenix.LiveView.Socket.t()}
  def mount(socket) do
    socket = ModalHook.mount_modal(socket, schedule_form: false, delete_schedule: false)

    {:ok, assign(socket, :schedule_menu_open, false)}
  end

  @impl Phoenix.LiveComponent
  @spec update(map(), Phoenix.LiveView.Socket.t()) :: {:ok, Phoenix.LiveView.Socket.t()}
  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> select_from_params()
      |> load_schedules()
      |> assign(saving: false)
      |> assign(form_errors: %{})
      |> assign_new(:custom_input_mode, fn -> CustomInputModeHelper.default_custom_mode() end)

    {:ok, socket}
  end

  @impl Phoenix.LiveComponent
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  # Schedule management

  def handle_event("toggle_schedule_menu", _params, socket) do
    {:noreply, assign(socket, :schedule_menu_open, not socket.assigns.schedule_menu_open)}
  end

  def handle_event("close_schedule_menu", _params, socket) do
    {:noreply, assign(socket, :schedule_menu_open, false)}
  end

  def handle_event("switch_tab", %{"tab" => schedule_id}, socket) do
    socket =
      socket
      # The menu acts on the active schedule, so leaving it open across a switch
      # would aim its actions at a schedule the user is no longer looking at.
      |> close_menu()
      |> assign(:selected_schedule_id, parse_id(schedule_id))
      |> load_schedules()

    {:noreply, patch_to_selected(socket)}
  end

  def handle_event("show_schedule_form", %{"mode" => "rename"}, socket) do
    with_selected(socket, fn schedule ->
      {:noreply,
       socket
       |> close_menu()
       |> ModalHook.show_modal(:schedule_form, %{mode: :rename, name: schedule.name})}
    end)
  end

  def handle_event("show_schedule_form", _params, socket) do
    {:noreply,
     socket
     |> close_menu()
     |> ModalHook.show_modal(:schedule_form, %{mode: :create, name: ""})}
  end

  def handle_event("hide_schedule_form", _params, socket) do
    {:noreply, ModalHook.hide_modal(socket, :schedule_form)}
  end

  def handle_event("save_schedule", %{"name" => name}, socket) do
    ModalHook.with_modal_data(socket, :schedule_form, fn %{mode: mode} = data ->
      save_schedule(socket, mode, data, String.trim(name))
    end)
  end

  def handle_event("duplicate_schedule", _params, socket) do
    with_selected(socket, fn schedule ->
      case Schedules.duplicate(schedule) do
        {:ok, copy} ->
          Flash.info(duplicate_message(schedule))
          {:noreply, select_and_reload(socket, copy.id)}

        {:error, {:break_outside_hours, day, break}} ->
          Flash.error(BreakHelpers.stale_break_message(day, break, socket.assigns.time_format))
          {:noreply, socket}

        {:error, reason} ->
          Flash.error(failure_message(reason))
          {:noreply, socket}
      end
    end)
  end

  def handle_event("set_default_schedule", _params, socket) do
    with_selected(socket, fn schedule ->
      case Schedules.set_default(schedule) do
        {:ok, updated} ->
          Flash.info(dgettext("dashboard_availability", "Default schedule updated"))
          {:noreply, select_and_reload(socket, updated.id)}

        {:error, reason} ->
          {:noreply, refuse_and_reload(socket, schedule, reason)}
      end
    end)
  end

  def handle_event("show_delete_schedule_modal", _params, socket) do
    with_selected(socket, fn schedule ->
      data = %{
        id: schedule.id,
        name: schedule.name,
        meeting_type_names: Schedules.meeting_type_names(schedule.id)
      }

      {:noreply,
       socket
       |> close_menu()
       |> ModalHook.show_modal(:delete_schedule, data)}
    end)
  end

  def handle_event("hide_delete_schedule_modal", _params, socket) do
    {:noreply, ModalHook.hide_modal(socket, :delete_schedule)}
  end

  def handle_event("confirm_delete_schedule", _params, socket) do
    ModalHook.with_modal_data(socket, :delete_schedule, fn data ->
      case Enum.find(socket.assigns.schedules, &(&1.id == data.id)) do
        nil -> {:noreply, ModalHook.hide_modal(socket, :delete_schedule)}
        schedule -> delete_schedule(socket, schedule)
      end
    end)
  end

  # Scheduling policy

  def handle_event(event, params, socket) when is_map_key(@policy_events, event) do
    update_policy_setting(socket, Map.fetch!(@policy_events, event), params)
  end

  def handle_event("focus_custom_input", %{"setting" => setting}, socket)
      when is_map_key(@policy_settings, setting) do
    enable_custom_policy(socket, Map.fetch!(@policy_settings, setting))
  end

  # State Management Functions

  @spec load_schedules(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  defp load_schedules(socket) do
    schedules = Schedules.list_for_profile(socket.assigns.profile.id)
    selected = pick_selected(schedules, socket.assigns[:selected_schedule_id])

    socket
    |> assign(:schedules, schedules)
    |> assign(:selected_schedule, selected)
    |> assign(:selected_schedule_id, selected && selected.id)
    |> assign(:meeting_type_names, meeting_type_names_for(selected))
    |> assign(:weekly_schedule, weekly_schedule_for(socket.assigns.profile.id, selected))
    |> assign(:saving, false)
  end

  defp meeting_type_names_for(nil), do: []
  defp meeting_type_names_for(schedule), do: Schedules.meeting_type_names(schedule.id)

  # The selected schedule lives in the query string so a reload, a bookmark or a
  # shared link reopens the same one. Anything unparseable is ignored rather
  # than clearing the selection, which would silently bounce the user to the
  # default schedule.
  defp select_from_params(socket) do
    case parse_id(socket.assigns[:params][@schedule_param]) do
      nil -> socket
      id -> assign(socket, :selected_schedule_id, id)
    end
  end

  defp patch_to_selected(%{assigns: %{selected_schedule: nil}} = socket) do
    push_patch(socket, to: ~p"/dashboard/availability")
  end

  defp patch_to_selected(socket) do
    query = [{@schedule_param, socket.assigns.selected_schedule.id}]
    push_patch(socket, to: ~p"/dashboard/availability?#{query}")
  end

  # The list is ordered default first, so the head is the natural fallback when
  # the previously selected schedule is gone.
  defp pick_selected([], _selected_id), do: nil

  defp pick_selected([first | _rest] = schedules, id),
    do: Enum.find(schedules, first, &(&1.id == id))

  defp weekly_schedule_for(_profile_id, nil), do: []

  defp weekly_schedule_for(profile_id, schedule) do
    weekly_schedule = WeeklySchedule.get_weekly_schedule(schedule.id)
    AvailabilityActions.ensure_complete_schedule(profile_id, weekly_schedule, schedule.id)
  end

  defp close_menu(socket), do: assign(socket, :schedule_menu_open, false)

  defp select_and_reload(socket, schedule_id) do
    socket
    |> close_menu()
    |> ModalHook.hide_modal(:schedule_form)
    |> ModalHook.hide_modal(:delete_schedule)
    |> assign(:selected_schedule_id, schedule_id)
    |> load_schedules()
    |> patch_to_selected()
  end

  defp with_selected(socket, fun) do
    case socket.assigns.selected_schedule do
      nil -> {:noreply, socket}
      schedule -> fun.(schedule)
    end
  end

  defp save_schedule(socket, :create, data, name) do
    case Schedules.create(socket.assigns.profile.id, %{name: name}) do
      {:ok, schedule} ->
        Flash.info(dgettext("dashboard_availability", "Schedule created"))
        {:noreply, select_and_reload(socket, schedule.id)}

      {:error, reason} ->
        {:noreply, show_schedule_error(socket, data, name, reason)}
    end
  end

  defp save_schedule(socket, :rename, data, name) do
    with_selected(socket, fn schedule ->
      case Schedules.rename(schedule, name) do
        {:ok, renamed} ->
          Flash.info(dgettext("dashboard_availability", "Schedule renamed"))
          {:noreply, select_and_reload(socket, renamed.id)}

        {:error, reason} ->
          {:noreply, show_schedule_error(socket, data, name, reason)}
      end
    end)
  end

  # Re-renders the open form with the typed name and the reason it was refused.
  defp show_schedule_error(socket, data, name, reason) do
    ModalHook.show_modal(
      socket,
      :schedule_form,
      data |> Map.put(:name, name) |> Map.put(:error, failure_message(reason))
    )
  end

  defp delete_schedule(socket, schedule) do
    case Schedules.delete(schedule) do
      {:ok, _schedule} ->
        Flash.info(dgettext("dashboard_availability", "Schedule deleted"))

        {:noreply,
         socket
         |> ModalHook.hide_modal(:delete_schedule)
         |> assign(:selected_schedule_id, nil)
         |> load_schedules()
         |> patch_to_selected()}

      {:error, reason} ->
        {:noreply, refuse_and_reload(socket, schedule, reason)}
    end
  end

  # Both refusals mean the page holds an outdated copy, changed in another tab
  # or by another session, so the list is read again rather than left offering
  # the action that was just refused.
  defp refuse_and_reload(socket, schedule, reason) do
    Flash.error(failure_message(reason))
    select_and_reload(socket, schedule.id)
  end

  # A copy carries the hours, breaks and rules but not what names specific
  # calendar days: the extra available times and any other date overrides.
  # Said only when the source actually had some, so the ordinary duplicate
  # stays a one-word confirmation.
  defp duplicate_message(source) do
    if Schedules.has_overrides?(source.id) do
      dgettext(
        "dashboard_availability",
        "Schedule duplicated. Its extra available times for specific dates were not copied."
      )
    else
      dgettext("dashboard_availability", "Schedule duplicated")
    end
  end

  defp parse_id(schedule_id) when is_binary(schedule_id) do
    case Integer.parse(schedule_id) do
      {id, _rest} -> id
      :error -> nil
    end
  end

  defp parse_id(schedule_id), do: schedule_id

  # Scheduling policy helpers

  defp update_policy_setting(%{assigns: %{selected_schedule: nil}} = socket, _field, _params),
    do: {:noreply, socket}

  defp update_policy_setting(socket, field, params) do
    submitted = params[Atom.to_string(field)] || params["value"] || policy_default(field)

    metadata = DashboardHelpers.get_security_metadata(socket)

    with {:ok, value} <- PolicyValidation.validate(field, submitted, metadata: metadata),
         {:ok, schedule} <-
           Schedules.update_policy(socket.assigns.selected_schedule, %{field => value}) do
      Flash.info(policy_flash(field, Map.fetch!(schedule, field)))

      socket =
        socket
        |> CustomInputModeHelper.toggle_custom_mode(field, params, value)
        |> assign_selected(schedule)

      {:noreply, socket}
    else
      {:error, reason} ->
        Flash.error(failure_message(reason))
        {:noreply, socket}
    end
  end

  defp enable_custom_policy(%{assigns: %{selected_schedule: nil}} = socket, _field),
    do: {:noreply, socket}

  defp enable_custom_policy(socket, field) do
    schedule = socket.assigns.selected_schedule
    current = Map.fetch!(schedule, field)

    custom_value =
      if current in CustomInputModeHelper.presets(field),
        do: Map.fetch!(@policy_custom_seed, field),
        else: current

    case Schedules.update_policy(schedule, %{field => custom_value}) do
      {:ok, updated} ->
        Flash.info(custom_policy_flash(field))

        {:noreply,
         socket
         |> CustomInputModeHelper.enable_custom_mode(field)
         |> assign_selected(updated)}

      {:error, reason} ->
        Flash.error(failure_message(reason))
        {:noreply, socket}
    end
  end

  defp assign_selected(socket, schedule) do
    schedules =
      Enum.map(socket.assigns.schedules, fn existing ->
        if existing.id == schedule.id, do: schedule, else: existing
      end)

    socket
    |> assign(:schedules, schedules)
    |> assign(:selected_schedule, schedule)
  end

  # Only reached when an event arrives carrying no value at all. Read from the
  # same table the schema's column defaults and the engine's fallbacks use, so a
  # value-less event lands on the rules the rest of the system already assumes.
  # `PolicyValidation.validate/3` sanitises its input as a string, hence the
  # conversion.
  defp policy_default(field) do
    Constraints.scheduling_policy_defaults() |> Map.fetch!(field) |> to_string()
  end

  defp policy_flash(:buffer_before_minutes, value),
    do:
      dgettext("dashboard_availability", "Buffer before meetings updated to %{minutes} minutes",
        minutes: value
      )

  defp policy_flash(:buffer_after_minutes, value),
    do:
      dgettext("dashboard_availability", "Buffer after meetings updated to %{minutes} minutes",
        minutes: value
      )

  defp policy_flash(:advance_booking_days, value),
    do:
      dgettext("dashboard_availability", "Advance booking window updated to %{days} days",
        days: value
      )

  defp policy_flash(:min_advance_hours, value),
    do:
      dgettext("dashboard_availability", "Minimum booking notice updated to %{hours} hours",
        hours: value
      )

  defp custom_policy_flash(:buffer_before_minutes),
    do: dgettext("dashboard_availability", "Buffer before meetings set to custom value")

  defp custom_policy_flash(:buffer_after_minutes),
    do: dgettext("dashboard_availability", "Buffer after meetings set to custom value")

  defp custom_policy_flash(:advance_booking_days),
    do: dgettext("dashboard_availability", "Advance booking set to custom value")

  defp custom_policy_flash(:min_advance_hours),
    do: dgettext("dashboard_availability", "Minimum notice set to custom value")

  defp failure_message(%Changeset{} = changeset),
    do: FormErrors.first(changeset, %{name: dgettext("dashboard_availability", "Schedule name")})

  defp failure_message(message) when is_binary(message), do: message

  defp failure_message(:schedule_limit_reached),
    do:
      dgettext(
        "dashboard_availability",
        "You have reached the limit of %{count} schedules. Delete one to add another.",
        count: Schedules.max_schedules()
      )

  defp failure_message(:cannot_delete_default),
    do:
      dgettext(
        "dashboard_availability",
        "Your default schedule cannot be deleted. Make another schedule the default first."
      )

  defp failure_message(:not_found),
    do: dgettext("dashboard_languages", "This item no longer exists.")

  defp failure_message(_reason),
    do: dgettext("dashboard_availability", "Something went wrong. Please try again.")

  @impl Phoenix.LiveComponent
  @spec render(map()) :: Phoenix.LiveView.Rendered.t()
  def render(assigns) do
    ~H"""
    <div>
      <.dashboard_page
        icon="hero-adjustments-horizontal"
        title={dgettext("dashboard_common", "Availability")}
        saving={@saving}
      >
        <ScheduleSwitcher.schedule_panel
          schedules={@schedules}
          selected_schedule={@selected_schedule}
          meeting_type_names={@meeting_type_names}
          max_schedules={Schedules.max_schedules()}
          menu_open={@schedule_menu_open}
          myself={@myself}
        >
          <.live_component
            module={ListComponent}
            id="availability-list"
            weekly_schedule={@weekly_schedule}
            profile={@profile}
            selected_schedule={@selected_schedule}
            time_format={@time_format}
            form_errors={@form_errors}
            client_ip={@client_ip}
            user_agent={@user_agent}
          />

          <%!-- Inside the panel: the times belong to the selected schedule. --%>
          <.live_component
            :if={@selected_schedule}
            module={ExtraAvailabilityCard}
            id={"availability-extra-#{@selected_schedule.id}"}
            schedule={@selected_schedule}
            profile={@profile}
            time_format={@time_format}
          />

          <PolicyCard.policy_card
            :if={@selected_schedule}
            schedule={@selected_schedule}
            myself={@myself}
            custom_input_mode={@custom_input_mode}
          />
        </ScheduleSwitcher.schedule_panel>

        <%!-- Outside the panel on purpose: a period is the profile's, not the
      selected schedule's, and inside the frame it would read as switching with
      the tabs. --%>
        <.live_component
          module={TimeOffCard}
          id="availability-time-off"
          profile={@profile}
          time_format={@time_format}
        />

        <ScheduleFormModal.schedule_form_modal
          id="schedule-form-modal"
          show={@show_schedule_form_modal}
          schedule_data={@schedule_form_modal_data}
          on_cancel={JS.push("hide_schedule_form", target: @myself)}
          myself={@myself}
        />

        <DeleteScheduleModal.delete_schedule_modal
          id="delete-schedule-modal"
          show={@show_delete_schedule_modal}
          schedule_data={@delete_schedule_modal_data}
          on_cancel={JS.push("hide_delete_schedule_modal", target: @myself)}
          on_confirm={JS.push("confirm_delete_schedule", target: @myself)}
        />
      </.dashboard_page>
    </div>
    """
  end
end
