defmodule TymeslotWeb.Dashboard.Automation.Slack.CrudHandlers do
  @moduledoc """
  Handles create, update, show-edit-form, and show-channel-picker events for
  Slack integrations.

  Saving a new webhook-URL integration, a new URL for one, or a different
  channel for an installed one needs a recent sign-in
  (`Tymeslot.Auth.RecentAuth`); a save refused for want of one hands over to
  `ConfirmIdentityComponent.request/2`, which keeps what was chosen and saves
  it once the user has confirmed.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Tymeslot.Features.AccessErrors, only: [is_access_error: 1]

  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Slack
  alias Tymeslot.Slack.InputValidation, as: SlackInputValidation
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Dashboard.Automation.FormFocus
  alias TymeslotWeb.Dashboard.Automation.Helpers, as: AutomationHelpers
  alias TymeslotWeb.Dashboard.Automation.Slack.FormHandlers
  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.RateLimit

  @spec handle_save_webhook(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_save_webhook(%{"slack" => params}, socket) do
    with_slack_write(params, :webhook_url, socket, fn sanitized ->
      persist_create(socket.assigns.current_user.id, sanitized, socket, params)
    end)
  end

  @spec handle_save_channel(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_save_channel(%{"slack" => params}, socket) do
    with_integration(socket, fn integration ->
      with_slack_write(params, :oauth_pending, socket, fn sanitized ->
        case Slack.set_channel(integration, sanitized, session_opts(socket)) do
          {:ok, _updated} ->
            Flash.info(dgettext("dashboard_automation_chat", "Slack channel saved"))
            {:noreply, socket |> close_form() |> AutomationHelpers.maybe_load_slack()}

          {:error, :reauthentication_required} ->
            {:noreply,
             ConfirmIdentityComponent.request(
               socket,
               {"slack_save_channel", %{"slack" => params}}
             )}

          {:error, %Ecto.Changeset{} = changeset} ->
            errors = FormErrors.first_per_field(changeset)
            Flash.error(dgettext("dashboard_automation_chat", "Failed to save channel"))
            {:noreply, assign(socket, :slack_form_errors, errors)}

          {:error, reason} when is_access_error(reason) ->
            {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}
        end
      end)
    end)
  end

  @spec handle_update(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_update(%{"slack" => params}, socket) do
    with_integration(socket, fn integration ->
      with_slack_write(params, socket.assigns.slack_form_mode, socket, fn sanitized ->
        case Slack.update_integration(integration, sanitized, session_opts(socket)) do
          {:ok, _updated} ->
            Flash.info(dgettext("dashboard_automation_chat", "Slack integration updated"))
            {:noreply, socket |> close_form() |> AutomationHelpers.maybe_load_slack()}

          {:error, :reauthentication_required} ->
            {:noreply,
             ConfirmIdentityComponent.request(socket, {"slack_update", %{"slack" => params}})}

          {:error, %Ecto.Changeset{} = changeset} ->
            errors = FormErrors.first_per_field(changeset)
            Flash.error(dgettext("dashboard_automation_chat", "Failed to update integration"))
            {:noreply, assign(socket, :slack_form_errors, errors)}

          {:error, reason} when is_access_error(reason) ->
            {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}
        end
      end)
    end)
  end

  @spec handle_show_edit_form(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_show_edit_form(%{"id" => id}, socket) do
    case AutomationHelpers.get_slack_for_user(socket, id) do
      {:ok, integration} ->
        mode = edit_mode_for(integration)

        {:noreply,
         socket
         |> assign(:show_slack_form, true)
         |> assign(:slack_form_mode, mode)
         |> assign(:slack_form_data, integration)
         |> assign(:slack_form_timestamp, System.system_time())
         |> assign(:slack_form_errors, %{})
         |> assign(:slack_form_values, edit_form_values(integration, mode))
         |> FormFocus.opened(:slack)}

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation_chat", "Slack integration not found"))
        {:noreply, socket}
    end
  end

  @spec handle_show_channel_picker(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_show_channel_picker(%{"id" => id}, socket) do
    case AutomationHelpers.get_slack_for_user(socket, id) do
      {:ok, integration} ->
        {:noreply,
         socket |> FormHandlers.open_oauth_form(integration) |> FormFocus.opened(:slack)}

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation_chat", "Slack integration not found"))
        {:noreply, socket}
    end
  end

  # ============================================================================
  # Private helpers
  # ============================================================================

  # Every Slack save (create, edit, channel pick) goes through here, so the
  # write limit and validation cannot be skipped by a new save path.
  defp with_slack_write(params, mode, socket, action) do
    RateLimit.with_rate_limit(
      RateLimiter.check(:webhook_write, socket.assigns.current_user.id),
      socket,
      fn ->
        case SlackInputValidation.validate_form(params,
               mode: mode,
               stored_name: AutomationHelpers.stored_name(socket.assigns.slack_form_data)
             ) do
          {:ok, sanitized} -> action.(sanitized)
          {:error, errors} -> {:noreply, assign(socket, :slack_form_errors, errors)}
        end
      end
    )
  end

  defp with_integration(socket, action) do
    case socket.assigns.slack_form_data do
      nil ->
        Flash.error(dgettext("dashboard_automation_chat", "Slack integration not found"))
        {:noreply, socket}

      integration ->
        action.(integration)
    end
  end

  defp persist_create(user_id, attrs, socket, params) do
    case Slack.create_webhook_integration(user_id, attrs, session_opts(socket)) do
      {:ok, _integration} ->
        Flash.info(dgettext("dashboard_automation_chat", "Slack integration created"))

        {:noreply,
         socket
         |> close_form()
         |> AutomationHelpers.maybe_load_slack()}

      {:error, %Ecto.Changeset{} = changeset} ->
        errors = FormErrors.first_per_field(changeset)
        Flash.error(dgettext("dashboard_automation_chat", "Failed to create integration"))
        {:noreply, assign(socket, :slack_form_errors, errors)}

      {:error, :reauthentication_required} ->
        {:noreply,
         ConfirmIdentityComponent.request(socket, {"slack_save_webhook", %{"slack" => params}})}

      {:error, :feature_disabled} ->
        Flash.error(
          dgettext(
            "dashboard_automation_chat",
            "Slack notifications are not enabled on this deployment."
          )
        )

        {:noreply, socket}

      {:error, reason} when is_access_error(reason) ->
        {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}
    end
  end

  defp session_opts(socket), do: [session_token: socket.assigns[:session_token]]

  defp close_form(socket) do
    socket
    |> assign(:show_slack_form, false)
    |> assign(:slack_form_data, nil)
    |> assign(:slack_form_errors, %{})
    |> assign(:slack_form_values, %{})
    |> FormFocus.closed(:slack, socket.assigns.slack_form_data)
  end

  defp edit_mode_for(%{app_mode: :oauth}), do: :oauth_existing
  defp edit_mode_for(%{app_mode: :webhook_url}), do: :webhook_url_existing
  defp edit_mode_for(_other), do: :webhook_url_existing

  defp edit_form_values(integration, :oauth_existing) do
    %{
      "name" => integration.name,
      "events" => integration.events,
      "channel_id" => integration.channel_id || "",
      "channel_name" => integration.channel_name || ""
    }
  end

  # Never round-trip the stored webhook URL into the form — that would render
  # the decrypted secret as a value in the DOM and LiveView diffs. Leave the
  # field blank; the validator treats a blank field as "keep current".
  defp edit_form_values(integration, :webhook_url_existing) do
    %{
      "name" => integration.name,
      "events" => integration.events,
      "webhook_url" => "",
      "webhook_channel_hint" => integration.webhook_channel_hint || ""
    }
  end
end
