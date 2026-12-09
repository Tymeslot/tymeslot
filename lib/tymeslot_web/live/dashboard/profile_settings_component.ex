defmodule TymeslotWeb.Dashboard.ProfileSettingsComponent do
  @moduledoc """
  LiveView component for managing user profile settings including timezone,
  display name, headline and bio, scheduling preferences, username and
  optional booking email sending identity.

  This component acts as a container for specialized profile settings forms.
  An overlay can append its own sections through `:profile_section_components`.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AppEnv
  alias Tymeslot.EmailSending
  alias TymeslotWeb.Components.Dashboard.Profile.DeleteAvatarModal

  alias TymeslotWeb.Dashboard.ProfileSettings.{
    AvatarUploadComponent,
    DisplayNameFormComponent,
    EmailSendingComponent,
    IntroFormComponent,
    LegalLinksFormComponent,
    TimeFormatFormComponent,
    TimezoneFormComponent,
    UsernameFormComponent
  }

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket,
       saving: false,
       shared_data: %{},
       section_components: AppEnv.get_env(:tymeslot, :profile_section_components, [])
     )}
  end

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    socket = assign(socket, assigns)

    {:ok,
     assign(socket, :custom_sender_available, smtp_available?(socket.assigns[:current_user]))}
  end

  defp smtp_available?(%{id: user_id}), do: EmailSending.available?(user_id)
  defp smtp_available?(_user), do: false

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div>
      <.dashboard_page
        icon="hero-user"
        title={dgettext("dashboard_common", "Profile")}
        saving={@saving}
      >
        <.card class="relative overflow-hidden">
          <div class="relative z-10 grid grid-cols-1 lg:grid-cols-3 gap-12 items-start">
            <%!-- Avatar Section --%>
            <.live_component
              module={AvatarUploadComponent}
              id="avatar-upload"
              profile={@profile}
              current_user={@current_user}
            />

            <%!-- Settings Forms Section --%>
            <div class="lg:col-span-2 space-y-10 lg:border-l-2 lg:border-tymeslot-50 lg:pl-12 pt-4">
              <.subsection_header
                size={:lg}
                level={2}
                icon="hero-user"
                title={dgettext("dashboard_profile", "Basic Information")}
              />

              <div class="space-y-10">
                <.live_component
                  module={DisplayNameFormComponent}
                  id="display-name-form"
                  profile={@profile}
                />

                <div class="border-t-2 border-tymeslot-50 pt-10">
                  <.live_component
                    module={IntroFormComponent}
                    id="intro-form-component"
                    profile={@profile}
                  />
                </div>

                <div class="border-t-2 border-tymeslot-50 pt-10">
                  <.live_component
                    module={LegalLinksFormComponent}
                    id="legal-links-form-component"
                    profile={@profile}
                  />
                </div>

                <div class="border-t-2 border-tymeslot-50 pt-10">
                  <.live_component
                    module={UsernameFormComponent}
                    id="username-form"
                    profile={@profile}
                    current_user={@current_user}
                  />
                </div>

                <div class="border-t-2 border-tymeslot-50 pt-10">
                  <.live_component
                    module={TimezoneFormComponent}
                    id="timezone-form"
                    profile={@profile}
                  />
                </div>

                <div class="border-t-2 border-tymeslot-50 pt-10">
                  <.live_component
                    module={TimeFormatFormComponent}
                    id="time-format-form"
                    current_user={@current_user}
                  />
                </div>

                <div :for={module <- @section_components} class="border-t-2 border-tymeslot-50 pt-10">
                  <.live_component
                    module={module}
                    id={"profile-section-#{inspect(module)}"}
                    current_user={@current_user}
                  />
                </div>
              </div>
            </div>
          </div>
        </.card>

        <.live_component
          :if={@custom_sender_available && Map.get(@shared_data, :smtp_settings_loaded, false)}
          module={EmailSendingComponent}
          id="email-sending-settings"
          current_user={@current_user}
          profile={@profile}
          smtp_settings={Map.get(@shared_data, :smtp_settings)}
          smtp_settings_loaded={true}
        />

        <%!-- Delete Avatar Modal (rendered outside card to avoid z-index stacking issues) --%>
        <.live_component
          module={DeleteAvatarModal}
          id="delete-avatar-modal"
          profile={@profile}
        />
      </.dashboard_page>
    </div>
    """
  end
end
