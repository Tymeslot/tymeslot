defmodule TymeslotWeb.Components.Dashboard.Integrations.Video.WherebyConfig do
  @moduledoc """
  Connect form for Whereby Embedded.

  Whereby is hosted and addressed by one account API key, so the organiser
  names the integration and pastes the key; the API host is shown read-only
  for reference.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Video.Providers.WherebyProvider

  alias TymeslotWeb.Components.Dashboard.Integrations.Shared.UIComponents

  alias TymeslotWeb.Components.Dashboard.Integrations.Video.SharedFormComponents,
    as: SharedForm

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     socket
     |> assign(:form_values, %{})
     |> assign(:form_errors, %{})
     |> assign(:saving, false)}
  end

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:form_values, fn -> %{} end)
     |> assign_new(:form_errors, fn -> %{} end)
     |> assign_new(:saving, fn -> false end)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id="whereby-video-config-modal" class="space-y-6">
      <UIComponents.provider_config_header
        provider="whereby"
        type="video"
        title={dgettext("dashboard_video", "Whereby")}
        tagline={
          dgettext("dashboard_video", "Hosted video meetings on your Whereby Embedded account")
        }
      />

      <form
        id="whereby-video-integration-form"
        phx-submit="add_integration"
        phx-change="track_form_change"
        phx-target={@target}
        class="space-y-5"
        novalidate
      >
        <input type="hidden" name="integration[provider]" value="whereby" />

        <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
          <SharedForm.integration_name_field
            form_errors={@form_errors}
            value={Map.get(@form_values, "name", dgettext("dashboard_video", "My Whereby"))}
            target={@target}
          />

          <.host_field id="whereby_api_host" />
        </div>

        <div class="md:col-span-2">
          <SharedForm.api_key_field
            id="whereby_api_key"
            name="integration[api_key]"
            value={Map.get(@form_values, "api_key", "")}
            placeholder={dgettext("dashboard_video", "your-whereby-api-key")}
            form_errors={@form_errors}
            target={@target}
            helper_text={
              dgettext(
                "dashboard_video",
                "Create the key in your Whereby Embedded dashboard, under Configure"
              )
            }
          />
        </div>

        <%= if error = SharedForm.form_level_error(@form_errors) do %>
          <SharedForm.error_banner error={error} />
        <% end %>

        <UIComponents.form_actions
          target={@target}
          saving={@saving}
        />
      </form>
    </div>
    """
  end

  @doc """
  The Whereby API host, shown read-only. Shared with the edit dialog so both
  explain the fixed address in the same words.
  """
  attr :id, :string, required: true

  @spec host_field(map()) :: Phoenix.LiveView.Rendered.t()
  def host_field(assigns) do
    assigns = assign(assigns, :host, WherebyProvider.api_host())

    ~H"""
    <SharedForm.locked_host_field
      id={@id}
      value={@host}
      tooltip={
        dgettext(
          "dashboard_video",
          "Whereby is a hosted service and always uses this API address, which cannot be changed."
        )
      }
      helper_text={
        dgettext(
          "dashboard_video",
          "Every booking gets its own room, created automatically on your account."
        )
      }
    />
    """
  end
end
