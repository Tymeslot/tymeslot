defmodule TymeslotWeb.Dashboard.Automation.WebhookEventHandlers do
  @moduledoc """
  Event handler implementations for webhook management in AutomationSettingsComponent.
  Each function takes event params and a socket, returning `{:noreply, socket}`.

  Creating a webhook, or pointing one at a new URL, needs a recent sign-in
  (`Tymeslot.Auth.RecentAuth`). The create form opens only after one; a save
  refused for want of one hands over to `ConfirmIdentityComponent.request/2`,
  which keeps what was typed and saves it once the user has confirmed.

  A created webhook opens in its edit form, the one place its security token
  is shown; an updated one returns to the list.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Tymeslot.Features.AccessErrors, only: [is_access_error: 1]

  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Webhooks
  alias Tymeslot.Webhooks.InputValidation, as: WebhookInputValidation
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent
  alias TymeslotWeb.Dashboard.Automation.FormFocus
  alias TymeslotWeb.Dashboard.Automation.Helpers, as: AutomationHelpers
  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Hooks.ModalHook
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Live.Shared.FormValidationHelpers
  alias TymeslotWeb.Live.Shared.RateLimit

  @spec handle_show_form(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_show_form(_params, socket) do
    if ConfirmIdentityComponent.recent_or_request(socket),
      do: {:noreply, open_webhook_form(socket, :create, nil)},
      else: {:noreply, socket}
  end

  @spec handle_close_form(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_close_form(_params, socket) do
    {:noreply, close_webhook_form(socket)}
  end

  @spec handle_validate_field(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_validate_field(%{"field" => field, "value" => value}, socket) do
    metadata = AutomationHelpers.get_security_metadata(socket)
    form_values = Map.put(socket.assigns.form_values, field, value)

    updated_errors =
      if is_binary(value) and String.trim(value) == "" do
        atom_field = FormValidationHelpers.atomize_field(field, ~w(name url events))
        FormValidationHelpers.delete_field_error(socket.assigns.form_errors, atom_field)
      else
        AutomationHelpers.validate_field(
          form_values,
          socket.assigns.form_errors,
          field,
          value,
          metadata,
          AutomationHelpers.stored_name(socket.assigns.webhook_form_data)
        )
      end

    {:noreply,
     socket
     |> assign(:form_values, form_values)
     |> assign(:form_errors, updated_errors)}
  end

  def handle_validate_field(%{"field" => field} = params, socket) do
    value = params["value"] || Map.get(socket.assigns.form_values, field, "")
    handle_validate_field(%{"field" => field, "value" => value}, socket)
  end

  @spec handle_toggle_event(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_toggle_event(%{"event" => event}, socket) do
    form_values = AutomationHelpers.toggle_event(socket.assigns.form_values, event)
    metadata = AutomationHelpers.get_security_metadata(socket)

    updated_errors =
      AutomationHelpers.validate_field(
        form_values,
        socket.assigns.form_errors,
        "events",
        Map.get(form_values, "events"),
        metadata,
        AutomationHelpers.stored_name(socket.assigns.webhook_form_data)
      )

    {:noreply,
     socket
     |> assign(:form_values, form_values)
     |> assign(:form_errors, updated_errors)}
  end

  @spec handle_create(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_create(%{"webhook" => params}, socket) do
    user_id = socket.assigns.current_user.id

    RateLimit.with_rate_limit(
      RateLimiter.check(:webhook_write, user_id),
      socket,
      fn ->
        do_webhook_write(
          params,
          socket,
          &Webhooks.create_webhook(user_id, &1, session_opts(socket)),
          "created"
        )
      end
    )
  end

  @spec handle_show_edit_form(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_show_edit_form(%{"id" => id}, socket) do
    case AutomationHelpers.get_webhook_for_user(socket, id) do
      {:ok, webhook} ->
        {:noreply, open_webhook_form(socket, :edit, webhook)}

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation", "Webhook not found"))
        {:noreply, socket}
    end
  end

  @spec handle_update(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_update(%{"webhook" => params}, socket) do
    case socket.assigns.webhook_form_data do
      nil ->
        {:noreply, socket}

      webhook ->
        user_id = socket.assigns.current_user.id

        RateLimit.with_rate_limit(
          RateLimiter.check(:webhook_write, user_id),
          socket,
          fn ->
            do_webhook_write(
              params,
              socket,
              &Webhooks.update_webhook(user_id, webhook.id, &1, session_opts(socket)),
              "updated"
            )
          end
        )
    end
  end

  @spec handle_show_delete_modal(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_show_delete_modal(%{"id" => id}, socket) do
    {:noreply,
     socket
     |> ModalHook.show_modal(:delete)
     |> assign(:webhook_to_delete, AutomationHelpers.parse_id(id))}
  end

  @spec handle_hide_delete_modal(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_hide_delete_modal(_params, socket) do
    {:noreply,
     socket
     |> ModalHook.hide_modal(:delete)
     |> assign(:webhook_to_delete, nil)}
  end

  @spec handle_delete(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_delete(_params, socket) do
    case socket.assigns.webhook_to_delete do
      nil ->
        {:noreply, socket}

      id ->
        case Webhooks.delete_webhook(socket.assigns.current_user.id, id) do
          {:ok, _result} ->
            Flash.info(dgettext("dashboard_automation", "Webhook deleted successfully"))

            {:noreply,
             socket
             |> ModalHook.hide_modal(:delete)
             |> assign(:webhook_to_delete, nil)
             |> AutomationHelpers.load_webhooks()}

          {:error, :not_found} ->
            Flash.error(dgettext("dashboard_automation", "Webhook not found"))
            {:noreply, socket}

          {:error, _reason} ->
            Flash.error(dgettext("dashboard_automation", "Failed to delete webhook"))
            {:noreply, socket}
        end
    end
  end

  @spec handle_toggle(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_toggle(%{"id" => id, "active" => active}, socket) when active in ["true", "false"] do
    user_id = socket.assigns.current_user.id

    case Webhooks.set_webhook_active(user_id, AutomationHelpers.parse_id(id), active == "true") do
      {:ok, _result} ->
        Flash.info(dgettext("dashboard_automation", "Webhook status updated"))
        {:noreply, AutomationHelpers.load_webhooks(socket)}

      {:error, :not_found} ->
        Flash.error(dgettext("dashboard_automation", "Webhook not found"))
        {:noreply, socket}

      {:error, reason}
      when is_access_error(reason) ->
        {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation", "Failed to update webhook status"))
        {:noreply, socket}
    end
  end

  @spec handle_test_connection(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_test_connection(%{"id" => id}, socket) do
    AutomationHelpers.do_rate_limited_test(
      socket,
      id,
      :testing_connection,
      # `test_webhook/2` reads the webhook itself, scoped to the acting user,
      # so the only thing to fetch first is who that is.
      &{:ok, &1.assigns.current_user.id},
      &Webhooks.test_webhook(&1, AutomationHelpers.parse_id(id)),
      {dgettext("dashboard_automation", "Webhook test successful! Check your endpoint."),
       dgettext("dashboard_automation", "Webhook not found")}
    )
  end

  @spec handle_show_deliveries(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_show_deliveries(%{"id" => id}, socket) do
    user_id = socket.assigns.current_user.id

    case Webhooks.delivery_log(user_id, AutomationHelpers.parse_id(id), limit: 50, days: 7) do
      {:ok, %{webhook: webhook, deliveries: deliveries, stats: stats}} ->
        {:noreply,
         socket
         |> ModalHook.show_modal(:deliveries)
         |> assign(selected_webhook: webhook, deliveries: deliveries, delivery_stats: stats)}

      {:error, :not_found} ->
        Flash.error(dgettext("dashboard_automation", "Webhook not found"))
        {:noreply, socket}
    end
  end

  @spec handle_show_regenerate_token_modal(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_show_regenerate_token_modal(%{"id" => id}, socket) do
    case AutomationHelpers.get_webhook_for_user(socket, id) do
      {:ok, webhook} ->
        {:noreply,
         socket
         |> ModalHook.show_modal(:regenerate_token)
         |> assign(:selected_webhook, webhook)}

      {:error, _reason} ->
        Flash.error(dgettext("dashboard_automation", "Webhook not found"))
        {:noreply, socket}
    end
  end

  @spec handle_hide_regenerate_token_modal(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_hide_regenerate_token_modal(_params, socket) do
    {:noreply,
     socket
     |> ModalHook.hide_modal(:regenerate_token)
     |> assign(:selected_webhook, nil)}
  end

  @spec handle_regenerate_token(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_regenerate_token(_params, socket) do
    user_id = socket.assigns.current_user.id

    RateLimit.with_rate_limit(RateLimiter.check(:webhook_token_regen, user_id), socket, fn ->
      do_regenerate_token(socket)
    end)
  end

  @spec handle_hide_deliveries(map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_hide_deliveries(_params, socket) do
    {:noreply,
     socket
     |> ModalHook.hide_modal(:deliveries)
     |> assign(:selected_webhook, nil)
     |> assign(:deliveries, [])
     |> assign(:delivery_stats, nil)}
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  defp do_webhook_write(params, socket, save_fn, verb) do
    metadata = AutomationHelpers.get_security_metadata(socket)

    case WebhookInputValidation.validate_webhook_form(params,
           metadata: metadata,
           stored_name: AutomationHelpers.stored_name(socket.assigns.webhook_form_data)
         ) do
      {:ok, sanitized} ->
        case save_fn.(sanitized) do
          {:ok, webhook} ->
            Flash.info(webhook_write_success_message(verb))

            {:noreply,
             socket |> leave_saved_form(verb, webhook) |> AutomationHelpers.load_webhooks()}

          {:error, %Ecto.Changeset{} = changeset} ->
            errors = FormErrors.first_per_field(changeset)
            Flash.error(webhook_write_failure_message(verb))
            {:noreply, assign(socket, :form_errors, errors)}

          {:error, reason}
          when is_access_error(reason) ->
            {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}

          {:error, :reauthentication_required} ->
            {:noreply,
             ConfirmIdentityComponent.request(socket, {write_event(verb), %{"webhook" => params}})}

          # `save_fn` is `Webhooks.create_webhook/3` or `update_webhook/4`,
          # whose specs only promise a changeset or one of the access-error
          # atoms above — but a case with no catch-all turns any drift from
          # that contract into a `CaseClauseError` instead of a flash.
          {:error, _other_reason} ->
            Flash.error(webhook_write_failure_message(verb))
            {:noreply, socket}
        end

      # A throttled save must flash rather than assign `%{form: ...}`, which the
      # modal does not render: the save would silently do nothing.
      {:error, :rate_limited} ->
        Flash.error(dgettext("dashboard_automation", "Too many requests. Please slow down."))

        {:noreply, socket}

      {:error, errors} ->
        {:noreply, assign(socket, :form_errors, errors)}
    end
  end

  defp session_opts(socket), do: [session_token: socket.assigns[:session_token]]

  defp write_event("created"), do: "create_webhook"
  defp write_event("updated"), do: "update_webhook"

  defp leave_saved_form(socket, "created", webhook), do: open_webhook_form(socket, :edit, webhook)
  defp leave_saved_form(socket, "updated", _webhook), do: close_webhook_form(socket)

  defp webhook_write_success_message("created") do
    dgettext(
      "dashboard_automation",
      "Webhook created successfully. Copy its security token from this page; you can find it again by editing the webhook."
    )
  end

  defp webhook_write_success_message("updated"),
    do: dgettext("dashboard_automation", "Webhook updated successfully")

  defp webhook_write_failure_message("created"),
    do: dgettext("dashboard_automation", "Failed to create webhook")

  defp webhook_write_failure_message("updated"),
    do: dgettext("dashboard_automation", "Failed to update webhook")

  defp do_regenerate_token(socket) do
    case socket.assigns.selected_webhook do
      nil ->
        {:noreply, socket}

      webhook ->
        case Webhooks.regenerate_token(socket.assigns.current_user.id, webhook.id) do
          {:ok, updated_webhook} ->
            Flash.info(dgettext("dashboard_automation", "Security token regenerated"))

            {:noreply,
             socket
             |> maybe_refresh_form_data(updated_webhook)
             |> ModalHook.hide_modal(:regenerate_token)
             |> assign(:selected_webhook, nil)
             |> AutomationHelpers.load_webhooks()}

          {:error, reason}
          when is_access_error(reason) ->
            {:noreply, AutomationHelpers.handle_feature_access_error(socket, reason)}

          {:error, _reason} ->
            Flash.error(dgettext("dashboard_automation", "Failed to regenerate token"))
            {:noreply, socket}
        end
    end
  end

  defp open_webhook_form(socket, :create, nil) do
    socket
    |> assign(:show_webhook_form, true)
    |> assign(:webhook_form_mode, :create)
    |> assign(:webhook_form_data, nil)
    |> assign(:webhook_form_timestamp, System.system_time())
    |> assign(:form_errors, %{})
    |> assign(:form_values, %{"name" => "", "url" => "", "events" => []})
    |> FormFocus.opened(:webhook)
  end

  defp open_webhook_form(socket, :edit, webhook) do
    socket
    |> assign(:show_webhook_form, true)
    |> assign(:webhook_form_mode, :edit)
    |> assign(:webhook_form_data, webhook)
    |> assign(:webhook_form_timestamp, System.system_time())
    |> assign(:form_errors, %{})
    |> assign(:form_values, %{
      "name" => webhook.name,
      "url" => webhook.url,
      "events" => webhook.events
    })
    |> FormFocus.opened(:webhook)
  end

  defp close_webhook_form(socket) do
    socket
    |> assign(:show_webhook_form, false)
    |> assign(:webhook_form_data, nil)
    |> assign(:form_errors, %{})
    |> assign(:form_values, %{})
    |> FormFocus.closed(:webhook, socket.assigns.webhook_form_data)
  end

  defp maybe_refresh_form_data(
         %{assigns: %{webhook_form_mode: :edit, webhook_form_data: %{id: form_id}}} = socket,
         %{id: form_id} = updated_webhook
       ) do
    assign(socket, :webhook_form_data, updated_webhook)
  end

  defp maybe_refresh_form_data(socket, _updated_webhook), do: socket
end
