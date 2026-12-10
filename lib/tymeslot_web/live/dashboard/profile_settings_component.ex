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
       custom_sender_owner_id: nil,
       custom_sender_available: false,
       section_components: AppEnv.get_env(:tymeslot, :profile_section_components, [])
     )}
  end

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    {:ok, socket |> assign(assigns) |> assign_custom_sender_access()}
  end

  # Read once per owner rather than on every dashboard render: availability
  # can be a subscription lookup. EmailSendingComponent keeps it current from
  # there and checks it again before each step towards sending.
  defp assign_custom_sender_access(
         %{assigns: %{current_user: %{id: id}, custom_sender_owner_id: id}} = socket
       ),
       do: socket

  defp assign_custom_sender_access(socket) do
    user_id =
      case socket.assigns[:current_user] do
        %{id: id} -> id
        _anonymous -> nil
      end

    assign(socket,
      custom_sender_owner_id: user_id,
      custom_sender_available: EmailSending.available?(user_id)
    )
  end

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
          :if={
            Map.get(@shared_data, :smtp_settings_loaded, false) and
              (@custom_sender_available or Map.get(@shared_data, :smtp_settings) != nil)
          }
          module={EmailSendingComponent}
          id="email-sending-settings"
          current_user={@current_user}
          session_token={@session_token}
          profile={@profile}
          available={@custom_sender_available}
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
