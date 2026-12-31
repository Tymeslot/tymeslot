defmodule TymeslotWeb.Dashboard.Automation.Telegram.StateHandlers do
  @moduledoc """
  Handles state-transition events for Telegram integrations: toggling, testing,
  re-enabling, disconnecting, and reconnecting.

  Reconnecting issues a link token any chat can claim, so it needs a recent
  sign-in (`Tymeslot.Auth.RecentAuth`); a refusal hands over to
  `ConfirmIdentityComponent.request/2`, which reconnects once the user has
  confirmed.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Tymeslot.Features.AccessErrors, only: [is_access_error: 1]

  alias Tymeslot.Telegram
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Dashboard.Automation.FormFocus
  alias TymeslotWeb.Dashboard.Automation.Helpers, as: AutomationHelpers
  alias TymeslotWeb.Live.Shared.Flash

  @spec handle_toggle(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_toggle(%{"id" => id, "active" => active}, socket)
      when active in ["true", "false"] do
    case AutomationHelpers.get_telegram_for_user(socket, id) do
      {:ok, integration} ->
        case Telegram.set_integration_active(integration, active == "true") do
          {:ok, _updated} ->
            Flash.info(dgettext("dashboard_automation_chat", "Integration status updated"))
            {:noreply, AutomationHelpers.maybe_load_telegram(socket)}

          {:error, :invalid_state} ->
            Flash.error(dgettext("dashboard_automation_chat", "Cannot toggle in current state"))
            {:noreply, socket}

          {:error, reason} when is_access_error(reason) ->
            {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}

          {:error, _reason} ->
            Flash.error(dgettext("dashboard_automation_chat", "Failed to update status"))
            {:noreply, socket}
        end

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation_chat", "Integration not found"))
        {:noreply, socket}
    end
  end

  @spec handle_test(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_test(%{"id" => id}, socket) do
    AutomationHelpers.do_rate_limited_test(
      socket,
      id,
      :telegram_testing,
      &AutomationHelpers.get_telegram_for_user(&1, id),
      &test_integration/1,
      {dgettext("dashboard_automation_chat", "Test message sent! Check Telegram."),
       dgettext("dashboard_automation_chat", "Integration not found")}
    )
  end

  # A plan refusal stays an atom, for the shared access-error flash.
  defp test_integration(integration) do
    case Telegram.test_integration(integration) do
      {:error, reason} when is_access_error(reason) -> {:error, reason}
      {:error, reason} -> {:error, Telegram.translate_error(reason)}
      :ok -> :ok
    end
  end

  @spec handle_reenable(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_reenable(%{"id" => id}, socket) do
    case AutomationHelpers.get_telegram_for_user(socket, id) do
      {:ok, integration} ->
        case Telegram.reenable_integration(integration) do
          {:ok, _updated} ->
            Flash.info(dgettext("dashboard_automation_chat", "Integration re-enabled"))
            {:noreply, AutomationHelpers.maybe_load_telegram(socket)}

          {:error, reason} when is_access_error(reason) ->
            {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}

          {:error, _reason} ->
            Flash.error(dgettext("dashboard_automation_chat", "Failed to re-enable"))
            {:noreply, socket}
        end

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation_chat", "Integration not found"))
        {:noreply, socket}
    end
  end

  @spec handle_disconnect(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_disconnect(%{"id" => id}, socket) do
    case AutomationHelpers.get_telegram_for_user(socket, id) do
      {:ok, integration} ->
        case Telegram.disconnect_integration(integration) do
          {:ok, _updated} ->
            Flash.info(dgettext("dashboard_automation_chat", "Telegram disconnected"))
            {:noreply, AutomationHelpers.maybe_load_telegram(socket)}

          {:error, :own_bot_mode} ->
            Flash.error(
              dgettext("dashboard_automation_chat", "Cannot disconnect in own-bot mode")
            )

            {:noreply, socket}

          {:error, :not_found} ->
            Flash.error(dgettext("dashboard_automation_chat", "Integration not found"))
            {:noreply, AutomationHelpers.maybe_load_telegram(socket)}
        end

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation_chat", "Integration not found"))
        {:noreply, socket}
    end
  end

  @spec handle_reconnect(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_reconnect(%{"id" => id}, socket) do
    case AutomationHelpers.get_telegram_for_user(socket, id) do
      {:ok, integration} ->
        if socket.assigns.telegram_link_timer do
          Process.cancel_timer(socket.assigns.telegram_link_timer)
        end

        case Telegram.reconnect_integration(integration,
               session_token: socket.assigns[:session_token]
             ) do
          {:ok, updated, deep_link} ->
            {:noreply, open_relink_form(socket, integration, updated, deep_link)}

          {:error, :reauthentication_required} ->
            {:noreply,
             ConfirmIdentityComponent.request(socket, {"reconnect_telegram", %{"id" => id}})}

          {:error, :own_bot_mode} ->
            Flash.error(dgettext("dashboard_automation_chat", "Cannot reconnect in own-bot mode"))
            {:noreply, socket}

          {:error, :not_found} ->
            Flash.error(dgettext("dashboard_automation_chat", "Integration not found"))
            {:noreply, AutomationHelpers.maybe_load_telegram(socket)}

          {:error, _reason} ->
            Flash.error(
              dgettext("dashboard_automation_chat", "Failed to generate link. Please try again.")
            )

            {:noreply, socket}
        end

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation_chat", "Integration not found"))
        {:noreply, socket}
    end
  end

  # The link step of the create form, for the chat the integration is waiting
  # on; it keeps the name and events the organiser chose.
  defp open_relink_form(socket, integration, updated, deep_link) do
    timer_ref =
      Process.send_after(
        self(),
        {:telegram_link_expired, updated.id},
        Telegram.link_token_ttl_ms()
      )

    socket
    |> assign(:show_telegram_form, true)
    |> assign(:telegram_form_mode, :create)
    |> assign(:telegram_form_data, updated)
    |> assign(:telegram_form_timestamp, System.system_time())
    |> assign(:telegram_form_errors, %{})
    |> assign(:telegram_form_values, %{
      "name" => integration.name,
      "events" => integration.events
    })
    |> assign(:telegram_wizard_step, 1)
    |> assign(:telegram_link_expired, false)
    |> assign(:telegram_deep_link, deep_link)
    |> assign(:telegram_link_timer, timer_ref)
    |> assign(:telegram_form_is_stub, false)
    |> AutomationHelpers.maybe_load_telegram()
    |> FormFocus.opened(:telegram)
  end
end
