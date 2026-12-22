defmodule TymeslotWeb.AdminDashboards do
  @moduledoc """
  Router macro serving the operational dashboards to admins: the metrics
  (`/metrics`) and the recorded errors (`/errors`).

  The calling scope must pipe through `TymeslotWeb.Plugs.RequireAdmin`. The
  hooks set here keep rechecking admin status once a page is open
  (`TymeslotWeb.Hooks.EnsureAdminHook`).

  ## Metrics

  `Phoenix.LiveDashboard` over `TymeslotWeb.Telemetry.metrics/0`. Its charts
  show only what arrives while the page is open. Nothing on it can change the
  running system: killing a process is off and no environment variable is
  shown. The Ecto stats page needs ecto_psql_extras, which is not installed,
  and the Request Logger page needs its plug in the endpoint, which is not
  there, so both are left out.

  ## Errors

  What ErrorTracker has recorded, with stack traces. This one writes as well
  as reads: an admin resolves or mutes an error on it, and a muted one raises
  no alert when it happens again.
  """

  alias ErrorTracker.Web.Router, as: ErrorTrackerRouter
  alias Phoenix.LiveDashboard.Router, as: LiveDashboardRouter

  @doc """
  Mounts both dashboards, relative to the enclosing scope.
  """
  defmacro admin_dashboards do
    on_mount =
      Macro.prewalk(
        quote do
          [
            {TymeslotWeb.Hooks.AuthLiveSessionHook, :ensure_authenticated},
            TymeslotWeb.Hooks.EnsureAdminHook
          ]
        end,
        &expand_alias(&1, __CALLER__)
      )

    quote do
      require ErrorTrackerRouter
      require LiveDashboardRouter

      LiveDashboardRouter.live_dashboard("/metrics",
        metrics: TymeslotWeb.Telemetry,
        csp_nonce_assign_key: :csp_nonce,
        on_mount: unquote(on_mount),
        live_session_name: :admin_metrics,
        ecto_repos: [],
        request_logger: false,
        allow_destructive_actions: false
      )

      ErrorTrackerRouter.error_tracker_dashboard("/errors",
        csp_nonce_assign_key: :csp_nonce,
        on_mount: unquote(on_mount),
        as: :admin_errors
      )
    end
  end

  # `error_tracker_dashboard/2` evaluates its options in the router's body,
  # where naming a hook makes the router depend on it, and on all it calls, at
  # compile time. Expanding the name as if inside a function keeps that a
  # runtime dependency, as `live_session/3` does for its own hooks.
  defp expand_alias({:__aliases__, _meta, _parts} = alias, env),
    do: Macro.expand(alias, %{env | function: {:mount, 3}})

  defp expand_alias(other, _env), do: other
end
