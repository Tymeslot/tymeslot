defmodule TymeslotWeb.Hooks.HostUpdatesHook do
  @moduledoc """
  Keeps every dashboard LiveView in touch with what the host does on their
  other pages.

  A calendar write that failed once the page it was made on had gone is told
  in a flash on the page they are on now
  (`Tymeslot.CalendarGrid.WriteReports`).

  A time zone changed in another tab reaches this one: its profile takes the
  new zone, and so every time shown from it, and the day's agenda is read
  again where it is shown. The calendar follows its profile
  (`TymeslotWeb.Dashboard.Calendar.SurfaceData.sync/1`).

  The messages are taken here, before the LiveView's own `handle_info/2`, so
  a LiveView needs no clause for them, whichever application mounts it.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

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

  defp handle_info({:calendar_write_failed, message}, socket) do
    {kind, text} = CalendarMessages.failure_message(message)
    {:halt, put_flash(socket, kind, text)}
  end

  defp handle_info({:timezone_changed, _user_id, timezone}, socket) do
    profile = %{socket.assigns.profile | timezone: timezone}
    {:halt, socket |> assign(:profile, profile) |> AgendaRefresh.refresh()}
  end

  defp handle_info(_message, socket), do: {:cont, socket}
end
