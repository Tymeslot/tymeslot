defmodule TymeslotWeb.Hooks.EnsureAdminHook do
  @moduledoc """
  LiveView on_mount hook that halts and redirects when the current user is
  not an admin. Pairs with `TymeslotWeb.Plugs.RequireAdmin` on the static
  request path so both initial render and live-socket mount enforce admin
  status.

  Assumes `:current_user` has already been assigned by an earlier hook
  (typically `AuthLiveSessionHook.ensure_authenticated`). If the assign is
  missing, that is treated as "not admin", as defence in depth.

  Demoting an admin does not disconnect their open sockets, so the hook also
  re-fetches the user from the database while the socket lives, and sends a
  user who is no longer an admin to their dashboard:

    * on every `handle_event` and `handle_params`, so a demoted session can
      neither perform privileged operations nor re-read admin data through a
      `live_patch`;
    * on `handle_info` at most once every five seconds (the
      `:admin_recheck_interval_ms` config key), since the metrics dashboard
      receives a message for every telemetry event it charts and its pages
      refresh themselves through `handle_info`. A demoted admin's open
      dashboard stops within that interval of its next message.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

  alias Tymeslot.AppEnv
  alias Tymeslot.Auth
  alias Tymeslot.Auth.UserSchema

  @default_recheck_interval_ms 5_000

  @spec on_mount(atom(), map(), map(), Phoenix.LiveView.Socket.t()) ::
          {:cont | :halt, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, _session, socket) do
    case socket.assigns[:current_user] do
      %UserSchema{is_admin: true} ->
        interval =
          AppEnv.get_env(:tymeslot, :admin_recheck_interval_ms, @default_recheck_interval_ms)

        socket =
          socket
          |> checked_now()
          |> attach_hook(:ensure_admin_per_event, :handle_event, fn _event, _params, socket ->
            reauthorize(socket)
          end)
          |> attach_hook(:ensure_admin_per_params, :handle_params, fn _params, _uri, socket ->
            reauthorize(socket)
          end)
          |> attach_hook(:ensure_admin_per_message, :handle_info, fn _message, socket ->
            reauthorize_if_due(socket, interval)
          end)

        {:cont, socket}

      _other ->
        {:halt, redirect(socket, to: "/dashboard")}
    end
  end

  defp reauthorize_if_due(socket, interval) do
    if now() - socket.private.admin_checked_at >= interval,
      do: reauthorize(socket),
      else: {:cont, socket}
  end

  defp reauthorize(socket) do
    user_id = socket.assigns.current_user.id

    case Auth.get_user(user_id) do
      {:ok, %UserSchema{is_admin: true} = user} ->
        {:cont, socket |> checked_now() |> assign(:current_user, user)}

      _other ->
        socket =
          socket
          |> put_flash(:error, dgettext("dashboard_admin", "Your admin access has been revoked."))
          |> push_navigate(to: "/dashboard")

        {:halt, socket}
    end
  end

  defp checked_now(socket), do: put_private(socket, :admin_checked_at, now())

  defp now, do: System.monotonic_time(:millisecond)
end
