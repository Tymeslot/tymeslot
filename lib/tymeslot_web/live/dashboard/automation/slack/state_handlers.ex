defmodule TymeslotWeb.Dashboard.Automation.Slack.StateHandlers do
  @moduledoc """
  Handles state-transition events for Slack integrations: toggling, testing,
  disconnecting, installing the app or reinstalling it, and re-enabling.

  Installing sends the browser to Slack only after a recent sign-in
  (`Tymeslot.Auth.RecentAuth`); a refusal hands over to
  `ConfirmIdentityComponent.request/2`, which goes on to Slack once the user
  has confirmed.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Tymeslot.Features.AccessErrors, only: [is_access_error: 1]

  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Slack
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Dashboard.Automation.Helpers, as: AutomationHelpers
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.RateLimit

  @spec handle_toggle_active(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_toggle_active(%{"id" => id, "active" => active}, socket)
      when active in ["true", "false"] do
    case AutomationHelpers.get_slack_for_user(socket, id) do
      {:ok, integration} ->
        case Slack.set_integration_active(integration, active == "true") do
          {:ok, _updated} ->
            Flash.info(dgettext("dashboard_automation_chat", "Integration status updated"))
            {:noreply, AutomationHelpers.maybe_load_slack(socket)}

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
        Flash.error(dgettext("dashboard_automation_chat", "Slack integration not found"))
        {:noreply, socket}
    end
  end

  @spec handle_test(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_test(%{"id" => id}, socket) do
    user_id = socket.assigns.current_user.id

    RateLimit.with_rate_limit(RateLimiter.check(:webhook_test, user_id), socket, fn ->
      run_test(id, socket)
    end)
  end

  defp run_test(id, socket) do
    entity_id = AutomationHelpers.parse_id(id)
    socket = assign(socket, :slack_testing, entity_id)

    case AutomationHelpers.get_slack_for_user(socket, id) do
      {:ok, integration} ->
        case Slack.test_integration(integration) do
          :ok ->
            Flash.info(dgettext("dashboard_automation_chat", "Test message sent! Check Slack."))
            {:noreply, assign(socket, :slack_testing, nil)}

          {:error, reason} when is_access_error(reason) ->
            {:noreply,
             socket
             |> AutomationHelpers.handle_feature_access_error(reason)
             |> assign(:slack_testing, nil)}

          {:error, reason} ->
            Flash.error(Slack.translate_error(reason))
            {:noreply, assign(socket, :slack_testing, nil)}
        end

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation_chat", "Slack integration not found"))
        {:noreply, assign(socket, :slack_testing, nil)}
    end
  end

  @doc """
  Disconnects an OAuth-mode integration by clearing its channel and demoting
  it back to `:pending_oauth`. Webhook URL integrations have no separate
  "disconnect" state — they are deleted instead.
  """
  @spec handle_disconnect(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_disconnect(%{"id" => id}, socket) do
    case AutomationHelpers.get_slack_for_user(socket, id) do
      {:ok, %{app_mode: :oauth} = integration} ->
        case Slack.disconnect(integration) do
          {:ok, _updated} ->
            Flash.info(
              dgettext(
                "dashboard_automation_chat",
                "Slack channel disconnected. Pick a new channel to reconnect."
              )
            )

            {:noreply, AutomationHelpers.maybe_load_slack(socket)}

          {:error, _changeset} ->
            Flash.error(dgettext("dashboard_automation_chat", "Failed to disconnect Slack"))
            {:noreply, socket}
        end

      {:ok, _other} ->
        Flash.error(dgettext("dashboard_automation_chat", "Cannot disconnect this integration"))
        {:noreply, socket}

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation_chat", "Slack integration not found"))
        {:noreply, socket}
    end
  end

  @doc "Starts installing the Slack app: \"Add to Slack\"."
  @spec handle_connect(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_connect(params, socket), do: start_install("slack_connect", params, socket)

  @doc "Restarts the install flow from scratch for an integration that lost its channel."
  @spec handle_reconnect(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_reconnect(params, socket), do: start_install("slack_reconnect", params, socket)

  # The redirect is the owning LiveView's (`{:external_redirect, url}`), so it
  # also works when the install is resumed after the identity confirmation.
  defp start_install(event, params, socket) do
    case Slack.initiate_oauth(socket.assigns.current_user.id,
           session_token: socket.assigns[:session_token]
         ) do
      {:ok, url} ->
        send(self(), {:external_redirect, url})
        {:noreply, socket}

      {:error, :reauthentication_required} ->
        {:noreply, ConfirmIdentityComponent.request(socket, {event, params})}

      {:error, reason} when is_access_error(reason) ->
        {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}

      {:error, reason} ->
        Flash.error(Slack.translate_error(reason))
        {:noreply, socket}
    end
  end

  @spec handle_reenable(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_reenable(%{"id" => id}, socket) do
    case AutomationHelpers.get_slack_for_user(socket, id) do
      {:ok, integration} ->
        case Slack.reenable_integration(integration) do
          {:ok, _updated} ->
            Flash.info(dgettext("dashboard_automation_chat", "Slack integration re-enabled"))
            {:noreply, AutomationHelpers.maybe_load_slack(socket)}

          {:error, reason} when is_access_error(reason) ->
            {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}

          {:error, _reason} ->
            Flash.error(dgettext("dashboard_automation_chat", "Failed to re-enable"))
            {:noreply, socket}
        end

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation_chat", "Slack integration not found"))
        {:noreply, socket}
    end
  end
end
