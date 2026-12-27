defmodule TymeslotWeb.Hooks.DashboardInitHook do
  @moduledoc """
  Consolidated hook for dashboard initialization.
  Handles onboarding checks, profile loading, and common dashboard state.
  """
  use Phoenix.VerifiedRoutes,
    endpoint: TymeslotWeb.Endpoint,
    router: TymeslotWeb.Router,
    statics: TymeslotWeb.static_paths()

  import Phoenix.LiveView
  import Phoenix.Component
  alias Tymeslot.Analytics
  alias Tymeslot.AppEnv
  alias Tymeslot.CalendarGrid
  alias Tymeslot.Dashboard.DashboardContext
  alias Tymeslot.Features
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Locales.WeekStart
  alias Tymeslot.Onboarding
  alias Tymeslot.Profiles
  alias Tymeslot.Utils.DateTimeUtils.TimeFormat
  alias TymeslotWeb.Components.Shared.PickerPreferences
  alias TymeslotWeb.Dashboard.ExtensionSchema

  @spec on_mount(:default, map(), map(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()} | {:halt, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, params, _session, socket) do
    user = socket.assigns[:current_user]

    cond do
      is_nil(user) ->
        # Let authentication hooks handle missing user
        {:cont, socket}

      !Onboarding.onboarding_completed?(user) ->
        {:halt, redirect(socket, to: Analytics.carry_utm(~p"/onboarding", params))}

      true ->
        mount_dashboard_data(user, socket)
    end
  end

  defp mount_dashboard_data(user, socket) do
    case load_profile_and_integration_status(user, socket) do
      {{:ok, profile}, integration_status} ->
        assign_dashboard_data(socket, user, profile, integration_status)

      # The account was deleted between sign-in and this mount: there is no
      # dashboard to show, and no session worth keeping.
      {{:error, :user_not_found}, _integration_status} ->
        {:halt, redirect(socket, to: ~p"/auth/login")}
    end
  end

  defp assign_dashboard_data(socket, user, profile, integration_status) do
    # Read extension/feature config once at mount so components receive stable assigns
    # rather than calling Application.get_env on every render.
    socket =
      socket
      |> assign(:profile, profile)
      |> assign(:integration_status, integration_status)
      # Resolved once here rather than per component: every dashboard surface
      # renders the same clock, and a meeting list must not query per row.
      # AppLocaleHook runs before this one, so the ambient locale is already the
      # organiser's when it supplies the preset.
      |> assign_preferences(user.id)
      |> assign(:payments_allowed, payments_allowed?(user.id))
      |> assign_new(:saving, fn -> false end)
      |> assign_new(:saving_timer_ref, fn -> nil end)
      |> assign(
        :sidebar_extensions,
        :tymeslot
        |> AppEnv.get_env(:dashboard_sidebar_extensions, [])
        |> ExtensionSchema.filter_valid()
      )
      |> assign(
        :feature_placeholder_components,
        AppEnv.get_env(:tymeslot, :feature_placeholder_components, %{})
      )
      |> assign(
        :dashboard_action_components,
        AppEnv.get_env(:tymeslot, :dashboard_action_components, %{})
      )
      |> assign(
        :dashboard_notice_components,
        AppEnv.get_env(:tymeslot, :dashboard_notice_components, [])
      )
      |> assign(
        :dashboard_feature_gates,
        AppEnv.get_env(:tymeslot, :dashboard_feature_gates, %{})
      )

    {:cont, socket}
  end

  # Read once for both: `time_format` for every surface that renders a clock,
  # the two together for the date and time pickers, wherever they sit.
  defp assign_preferences(socket, user_id) do
    preferences = CalendarGrid.get_or_create_preferences(user_id)

    time_format =
      TimeFormat.resolve(preferences.time_format, Gettext.get_locale(TymeslotWeb.Gettext))

    PickerPreferences.put_time_format(time_format)
    PickerPreferences.put_week_start(WeekStart.parse(preferences.week_start_day))

    assign(socket, :time_format, time_format)
  end

  # The static render is thrown away the moment the socket connects, but
  # several dashboard surfaces (onboarding checklist, theme lock overlay,
  # calendar-connect banner) branch on `integration_status` in that first
  # paint too, so it must be the real value there, not the all-false
  # default — otherwise a fully set-up host sees a false "setup incomplete"
  # flash before the socket connects. `DashboardContext.get_integration_status/1`
  # is a handful of small indexed queries, so fetching it synchronously here is
  # cheap.
  defp load_profile_and_integration_status(user, socket) do
    if connected?(socket) do
      fetch_profile_and_integration_status(user)
    else
      {load_profile!(user), DashboardContext.get_integration_status(user.id)}
    end
  end

  defp fetch_profile_and_integration_status(user) do
    # Load profile and integration status concurrently — they are independent
    profile_task =
      Tasks.async_nolink(Tymeslot.TaskSupervisor, fn -> load_profile!(user) end)

    integration_task =
      Tasks.async_nolink(Tymeslot.TaskSupervisor, fn ->
        DashboardContext.get_integration_status(user.id)
      end)

    results = Task.yield_many([profile_task, integration_task], :timer.seconds(5))

    Enum.each(results, fn
      {task, nil} -> Task.shutdown(task, :brutal_kill)
      _result -> :ok
    end)

    # A read that timed out or failed is made again for both, synchronously like
    # the time-format and payments reads below. The status has defaults to fall
    # back on (`get_integration_status/1`); the profile has none: every section
    # keys its queries off `profile.id` and every save writes the row, so an
    # unsaved struct only moves the crash to the host's first save and throws
    # away what they typed. If the database cannot answer the second load
    # either, the mount fails and LiveView rejoins.
    profile =
      case Enum.at(results, 0) do
        {_task, {:ok, value}} -> value
        _timeout_or_error -> load_profile!(user)
      end

    integration_status =
      case Enum.at(results, 1) do
        {_task, {:ok, value}} -> value
        _timeout_or_error -> DashboardContext.get_integration_status(user.id)
      end

    {profile, integration_status}
  end

  # Signup and onboarding both create the profile, so a finished host without
  # one is an anomaly; creating it here as onboarding does keeps the dashboard
  # on a stored row instead of one that cannot be saved. A user deleted
  # meanwhile is the one refusal handed back; anything else still raises.
  defp load_profile!(user) do
    case Profiles.get_or_create_profile(user.id) do
      {:ok, profile} -> {:ok, profile}
      {:error, :user_not_found} = gone -> gone
    end
  end

  defp payments_allowed?(user_id), do: Features.meeting_payments_allowed?(user_id)
end
