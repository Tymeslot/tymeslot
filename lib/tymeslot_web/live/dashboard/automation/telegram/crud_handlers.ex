defmodule TymeslotWeb.Dashboard.Automation.Telegram.CrudHandlers do
  @moduledoc """
  Handles create, update, and show-edit-form events for Telegram integrations.

  Creating an own-bot integration, or changing its chat or bot token, needs a
  recent sign-in (`Tymeslot.Auth.RecentAuth`); a save refused for want of one
  hands over to `ConfirmIdentityComponent.request/2`, which keeps what was
  typed and saves it once the user has confirmed.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Tymeslot.Features.AccessErrors, only: [is_access_error: 1]

  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Telegram
  alias Tymeslot.Telegram.InputValidation, as: TelegramInputValidation
  alias Tymeslot.Telegram.TelegramIntegrationSchema
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Dashboard.Automation.Helpers, as: AutomationHelpers
  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.RateLimit

  @spec handle_create(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_create(%{"telegram" => params}, socket) do
    with_telegram_write(params, :create, socket, fn bot_mode, sanitized ->
      if bot_mode == :own do
        test_and_save_telegram(socket.assigns.current_user.id, sanitized, socket, params)
      else
        test_and_update_telegram(sanitized, socket)
      end
    end)
  end

  @spec handle_update(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_update(%{"telegram" => params}, socket) do
    case socket.assigns.telegram_form_data do
      nil ->
        {:noreply, socket}

      integration ->
        with_telegram_write(params, :edit, socket, fn _bot_mode, sanitized ->
          case Telegram.update_integration(integration, sanitized, session_opts(socket)) do
            {:ok, _updated} ->
              Flash.info(
                dgettext("dashboard_automation_chat", "Integration updated successfully")
              )

              {:noreply,
               socket
               |> assign(:show_telegram_form, false)
               |> assign(:telegram_form_data, nil)
               |> assign(:telegram_form_errors, %{})
               |> assign(:telegram_form_values, %{})
               |> AutomationHelpers.maybe_load_telegram()}

            {:error, %Ecto.Changeset{} = changeset} ->
              errors = FormErrors.first_per_field(changeset)
              Flash.error(dgettext("dashboard_automation_chat", "Failed to update integration"))
              {:noreply, assign(socket, :telegram_form_errors, errors)}

            {:error, :reauthentication_required} ->
              {:noreply, await_identity(socket, "update_telegram", params)}

            {:error, reason}
            when is_access_error(reason) ->
              {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}
          end
        end)
    end
  end

  @spec handle_show_edit_form(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_show_edit_form(%{"id" => id}, socket) do
    case AutomationHelpers.get_telegram_for_user(socket, id) do
      {:ok, integration} ->
        {:noreply,
         socket
         |> assign(:show_telegram_form, true)
         |> assign(:telegram_form_mode, :edit)
         |> assign(:telegram_form_data, integration)
         |> assign(:telegram_form_timestamp, System.system_time())
         |> assign(:telegram_form_errors, %{})
         |> assign(:telegram_form_values, %{
           "name" => integration.name,
           "events" => integration.events,
           "chat_id" => if(integration.bot_mode == :own, do: integration.chat_id || "", else: "")
         })}

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation_chat", "Integration not found"))
        {:noreply, socket}
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp with_telegram_write(params, mode, socket, action) do
    user_id = socket.assigns.current_user.id
    bot_mode = Telegram.form_bot_mode(mode, socket.assigns.telegram_form_data)

    RateLimit.with_rate_limit(
      RateLimiter.check(:webhook_write, user_id),
      socket,
      fn ->
        case TelegramInputValidation.validate_form(params,
               bot_mode: bot_mode,
               mode: mode,
               stored_name: AutomationHelpers.stored_name(socket.assigns.telegram_form_data)
             ) do
          {:ok, sanitized} -> action.(bot_mode, sanitized)
          {:error, errors} -> {:noreply, assign(socket, :telegram_form_errors, errors)}
        end
      end
    )
  end

  defp test_and_save_telegram(user_id, sanitized, socket, params) do
    test_integration = %TelegramIntegrationSchema{
      user_id: user_id,
      bot_mode: :own,
      bot_token: sanitized[:bot_token],
      chat_id: sanitized[:chat_id]
    }

    case Telegram.test_integration(test_integration) do
      :ok ->
        save_telegram(user_id, sanitized, socket, params)

      {:error, reason} when is_access_error(reason) ->
        {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}

      {:error, reason} ->
        Flash.error(
          dgettext("dashboard_automation_chat", "Test failed: %{reason}",
            reason: Telegram.translate_error(reason)
          )
        )

        {:noreply, socket}
    end
  end

  defp save_telegram(user_id, sanitized, socket, params) do
    case Telegram.create_integration(user_id, sanitized, session_opts(socket)) do
      {:ok, _integration} ->
        Flash.info(dgettext("dashboard_automation_chat", "Telegram integration created"))

        {:noreply,
         socket
         |> assign(:show_telegram_form, false)
         |> assign(:telegram_form_data, nil)
         |> assign(:telegram_form_errors, %{})
         |> assign(:telegram_form_values, %{})
         |> AutomationHelpers.maybe_load_telegram()}

      {:error, %Ecto.Changeset{} = changeset} ->
        errors = FormErrors.first_per_field(changeset)
        Flash.error(dgettext("dashboard_automation_chat", "Failed to create integration"))
        {:noreply, assign(socket, :telegram_form_errors, errors)}

      {:error, :reauthentication_required} ->
        {:noreply, await_identity(socket, "create_telegram", params)}

      {:error, reason} when is_access_error(reason) ->
        {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}
    end
  end

  defp session_opts(socket), do: [session_token: socket.assigns[:session_token]]

  defp await_identity(socket, event, params),
    do: ConfirmIdentityComponent.request(socket, {event, %{"telegram" => params}})

  defp test_and_update_telegram(sanitized, socket) do
    case socket.assigns.telegram_form_data do
      nil ->
        Flash.error(
          dgettext("dashboard_automation_chat", "Integration not found. Please try again.")
        )

        {:noreply, socket}

      integration ->
        case Telegram.update_integration(integration, sanitized) do
          {:ok, _updated} ->
            if socket.assigns.telegram_link_timer do
              Process.cancel_timer(socket.assigns.telegram_link_timer)
            end

            Flash.info(dgettext("dashboard_automation_chat", "Telegram integration saved"))

            {:noreply,
             socket
             |> assign(:show_telegram_form, false)
             |> assign(:telegram_form_data, nil)
             |> assign(:telegram_form_errors, %{})
             |> assign(:telegram_form_values, %{})
             |> assign(:telegram_link_timer, nil)
             |> assign(:telegram_deep_link, nil)
             |> assign(:telegram_link_expired, false)
             |> assign(:telegram_form_is_stub, false)
             |> AutomationHelpers.maybe_load_telegram()}

          {:error, %Ecto.Changeset{} = changeset} ->
            errors = FormErrors.first_per_field(changeset)
            Flash.error(dgettext("dashboard_automation_chat", "Failed to save integration"))
            {:noreply, assign(socket, :telegram_form_errors, errors)}

          {:error, reason} when is_access_error(reason) ->
            {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}
        end
    end
  end
end
