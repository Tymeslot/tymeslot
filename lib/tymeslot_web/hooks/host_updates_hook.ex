defmodule TymeslotWeb.Hooks.HostUpdatesHook do
  @moduledoc """
  Keeps every dashboard LiveView in touch with what the host does on their
  other pages.

  A calendar write that failed, or left the host something to do, once the
  page it was made on had gone is told in a flash on the page they are on now
  (`Tymeslot.CalendarGrid.WriteReports`). Several can end close together, so
  each joins what its flash already says rather than replacing it.

  A time zone changed in another tab reaches this one: its profile takes the
  new zone, and so every time shown from it, and the day's agenda is read
  again where it is shown. The calendar follows its profile
  (`TymeslotWeb.Dashboard.Calendar.SurfaceData.sync/1`). A LiveView that keeps
  the zone, or anything worked out in it, elsewhere than in its profile
  exports `timezone_changed/1` to read that again.

  The messages are taken here, before the LiveView's own `handle_info/2`, so
  a LiveView needs no clause for them, whichever application mounts it.
  """

  @doc "Reads again what the LiveView keeps in the host's zone; its profile has the new one."
  @callback timezone_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  @optional_callbacks timezone_changed: 1

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

  alias Phoenix.Flash
  alias Phoenix.LiveView.Socket
  alias Tymeslot.CalendarGrid.WriteReports
  alias Tymeslot.Profiles
  alias TymeslotWeb.Dashboard.AgendaRefresh
  alias TymeslotWeb.Dashboard.CalendarMessages

  @spec on_mount(:default, map(), map(), Socket.t()) :: {:cont, Socket.t()}
  def on_mount(:default, _params, _session, %{assigns: %{current_user: %{id: user_id}}} = socket) do
    if connected?(socket) do
      :ok = WriteReports.listen(user_id)
      _subscribed = Profiles.subscribe_to_timezone(user_id)
      {:cont, attach_hook(socket, :host_updates, :handle_info, &handle_info/2)}
    else
      {:cont, socket}
    end
  end

  def on_mount(:default, _params, _session, socket), do: {:cont, socket}

  defp handle_info({:calendar_write_report, message}, socket) do
    {:halt, message |> CalendarMessages.report_messages() |> Enum.reduce(socket, &add_flash/2)}
  end

  defp handle_info({:timezone_changed, _user_id, timezone}, socket) do
    profile = %{socket.assigns.profile | timezone: timezone}
    socket = socket |> assign(:profile, profile) |> AgendaRefresh.refresh()

    if function_exported?(socket.view, :timezone_changed, 1),
      do: {:halt, socket.view.timezone_changed(socket)},
      else: {:halt, socket}
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  defp add_flash({kind, text}, socket) do
    shown = Flash.get(socket.assigns.flash, kind)

    cond do
      is_nil(shown) -> put_flash(socket, kind, text)
      String.contains?(shown, text) -> socket
      true -> put_flash(socket, kind, "#{shown} • #{text}")
    end
  end
end
