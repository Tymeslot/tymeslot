defmodule TymeslotWeb.Dashboard.Automation.Telegram.FormHandlers do
  @moduledoc """
  Handles form lifecycle events for Telegram integrations: showing/closing the form,
  refreshing the link token, validating fields, and toggling events.

  Opening the form starts linking a chat (shared bot) or asks for one (own
  bot), and refreshing the link issues a new link token, so each needs a
  recent sign-in (`Tymeslot.Auth.RecentAuth`). A refused step hands over to
  `ConfirmIdentityComponent.request/2`, which repeats it once the user has
  confirmed.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Tymeslot.Features.AccessErrors, only: [is_access_error: 1]

  alias Tymeslot.Telegram
  alias Tymeslot.Telegram.InputValidation, as: TelegramInputValidation
  alias Tymeslot.Telegram.TelegramIntegrationSchema
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Dashboard.Automation.FormFocus
  alias TymeslotWeb.Dashboard.Automation.Helpers, as: AutomationHelpers
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.FormValidationHelpers

  @spec handle_show_form(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_show_form(_params, socket) do
    cond do
      Telegram.shared_bot_mode?() -> start_link_flow(socket)
      ConfirmIdentityComponent.recent_or_request(socket) -> {:noreply, open_own_bot_form(socket)}
      true -> {:noreply, socket}
    end
  end

  defp start_link_flow(socket) do
    case Telegram.start_link_flow(socket.assigns.current_user.id, session_opts(socket)) do
      {:ok, integration, deep_link} ->
        timer_ref =
          Process.send_after(
            self(),
            {:telegram_link_expired, integration.id},
            Telegram.link_token_ttl_ms()
          )

        {:noreply,
         socket
         |> assign(:show_telegram_form, true)
         |> assign(:telegram_form_mode, :create)
         |> assign(:telegram_form_data, integration)
         |> assign(:telegram_form_timestamp, System.system_time())
         |> assign(:telegram_form_errors, %{})
         |> assign(:telegram_form_values, %{"name" => "", "events" => []})
         |> assign(:telegram_wizard_step, 1)
         |> assign(:telegram_link_expired, false)
         |> assign(:telegram_deep_link, deep_link)
         |> assign(:telegram_link_timer, timer_ref)
         |> assign(:telegram_form_is_stub, true)
         |> FormFocus.opened(:telegram)}

      {:error, :reauthentication_required} ->
        {:noreply, ConfirmIdentityComponent.request(socket, {"show_telegram_form", %{}})}

      {:error, reason} when is_access_error(reason) ->
        {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}

      {:error, _reason} ->
        Flash.error(
          dgettext(
            "dashboard_automation_chat",
            "Failed to initialise integration. Please try again."
          )
        )

        {:noreply, socket}
    end
  end

  defp open_own_bot_form(socket) do
    socket
    |> assign(:show_telegram_form, true)
    |> assign(:telegram_form_mode, :create)
    |> assign(:telegram_form_data, nil)
    |> assign(:telegram_form_timestamp, System.system_time())
    |> assign(:telegram_form_errors, %{})
    |> assign(:telegram_form_values, %{"name" => "", "events" => []})
    |> assign(:telegram_wizard_step, 1)
    |> assign(:telegram_link_expired, false)
    |> assign(:telegram_deep_link, nil)
    |> FormFocus.opened(:telegram)
  end

  @spec handle_close_form(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_close_form(_params, socket) do
    if socket.assigns.telegram_link_timer do
      Process.cancel_timer(socket.assigns.telegram_link_timer)
    end

    maybe_discard_stub(socket.assigns)

    {:noreply, reset_form(socket)}
  end

  @spec handle_refresh_link(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_refresh_link(_params, socket) do
    if socket.assigns.telegram_link_timer do
      Process.cancel_timer(socket.assigns.telegram_link_timer)
    end

    integration = socket.assigns.telegram_form_data

    case Telegram.refresh_link_token(integration, session_opts(socket)) do
      {:ok, token} ->
        deep_link = Telegram.build_deep_link(token)

        timer_ref =
          Process.send_after(
            self(),
            {:telegram_link_expired, integration.id},
            Telegram.link_token_ttl_ms()
          )

        {:noreply,
         socket
         |> assign(:telegram_deep_link, deep_link)
         |> assign(:telegram_link_expired, false)
         |> assign(:telegram_link_timer, timer_ref)}

      {:error, :not_found} ->
        Flash.error(dgettext("dashboard_automation_chat", "Integration not found"))
        {:noreply, reset_form(socket)}

      {:error, :reauthentication_required} ->
        {:noreply, ConfirmIdentityComponent.request(socket, {"refresh_telegram_link", %{}})}

      {:error, _reason} ->
        Flash.error(
          dgettext("dashboard_automation_chat", "Failed to generate link. Please try again.")
        )

        {:noreply, socket}
    end
  end

  @spec handle_validate_field(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_validate_field(%{"field" => field, "value" => value}, socket) do
    form_values = Map.put(socket.assigns.telegram_form_values, field, value)
    mode = socket.assigns.telegram_form_mode
    bot_mode = Telegram.form_bot_mode(mode, socket.assigns.telegram_form_data)
    allowed_fields = ~w(name bot_token chat_id events)
    field_atom = FormValidationHelpers.atomize_field(field, allowed_fields)

    updated_errors =
      if is_binary(value) and String.trim(value) == "" do
        FormValidationHelpers.delete_field_error(socket.assigns.telegram_form_errors, field_atom)
      else
        case TelegramInputValidation.validate_form(form_values,
               bot_mode: bot_mode,
               mode: mode,
               stored_name: AutomationHelpers.stored_name(socket.assigns.telegram_form_data)
             ) do
          {:ok, _validated} ->
            FormValidationHelpers.delete_field_error(
              socket.assigns.telegram_form_errors,
              field_atom
            )

          {:error, errs} ->
            if field_error = Map.get(errs, field_atom) do
              Map.put(socket.assigns.telegram_form_errors, field_atom, field_error)
            else
              FormValidationHelpers.delete_field_error(
                socket.assigns.telegram_form_errors,
                field_atom
              )
            end
        end
      end

    {:noreply,
     socket
     |> assign(:telegram_form_values, form_values)
     |> assign(:telegram_form_errors, updated_errors)}
  end

  def handle_validate_field(%{"field" => field} = params, socket) do
    value = params["value"] || Map.get(socket.assigns.telegram_form_values, field, "")
    handle_validate_field(%{"field" => field, "value" => value}, socket)
  end

  @spec handle_toggle_event(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_toggle_event(%{"event" => event}, socket) do
    form_values = AutomationHelpers.toggle_event(socket.assigns.telegram_form_values, event)
    {:noreply, assign(socket, :telegram_form_values, form_values)}
  end

  defp session_opts(socket), do: [session_token: socket.assigns[:session_token]]

  defp maybe_discard_stub(%{
         telegram_form_is_stub: true,
         telegram_form_mode: :create,
         telegram_form_data: %TelegramIntegrationSchema{} = stub
       }),
       do: Telegram.discard_pending(stub)

  defp maybe_discard_stub(_assigns), do: :ok

  defp reset_form(socket) do
    socket
    |> assign(:show_telegram_form, false)
    |> assign(:telegram_form_data, nil)
    |> assign(:telegram_form_errors, %{})
    |> assign(:telegram_form_values, %{})
    |> assign(:telegram_link_timer, nil)
    |> assign(:telegram_deep_link, nil)
    |> assign(:telegram_link_expired, false)
    |> assign(:telegram_form_is_stub, false)
    |> AutomationHelpers.maybe_load_telegram()
    |> FormFocus.closed(:telegram, socket.assigns.telegram_form_data)
  end
end
