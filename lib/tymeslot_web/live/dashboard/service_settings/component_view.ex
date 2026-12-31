defmodule TymeslotWeb.Dashboard.ServiceSettings.ComponentView do
  @moduledoc """
  Markup for the meeting (service) settings component.

  Keeps `ServiceSettingsComponent` focused on lifecycle and event routing, as
  `CalendarSettings.ComponentView` does for `CalendarSettingsComponent`.
  `settings/1` receives the component's assigns unchanged (its `render/1`
  delegates straight to it), so LiveView change tracking is preserved.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.BookingPages
  alias Tymeslot.MeetingTypes.OneOffEvents
  alias TymeslotWeb.Components.Dashboard.MeetingTypes.BookingLinkModal
  alias TymeslotWeb.Components.Dashboard.MeetingTypes.DeleteMeetingTypeModal
  alias TymeslotWeb.Dashboard.MeetingSettings.EventsListComponent
  alias TymeslotWeb.Dashboard.MeetingSettings.InvitationsComponent
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypesListComponent
  alias TymeslotWeb.Dashboard.MeetingSettings.NotTakingBookings
  alias TymeslotWeb.Dashboard.MeetingSettings.SchedulingSettingsComponent
  alias TymeslotWeb.Endpoint

  @doc "The id of the add and edit form's heading."
  @spec editor_title_id() :: String.t()
  def editor_title_id, do: "meeting-type-editor-title"

  @spec settings(map()) :: Phoenix.LiveView.Rendered.t()
  def settings(assigns) do
    assigns = assign(assigns, :unbookable_reason, unbookable_reason(assigns))

    ~H"""
    <div id={@id}>
      <.dashboard_page
        icon="hero-squares-2x2"
        title={dgettext("dashboard_common", "Meeting Types")}
      >
        <:actions :if={
          !@show_add_form and !@editing_type and
            Enum.any?(@meeting_types, &(not OneOffEvents.one_off?(&1)))
        }>
          <MeetingTypesListComponent.add_meeting_type_button parent_myself={@myself} />
        </:actions>
        <%= if (@show_edit_overlay && @editing_type) || @show_add_form do %>
          <%!-- Form View (Add or Edit) --%>
          <div
            id="meeting-type-config-view"
            phx-hook="ScrollReset"
            data-action={if @editing_type, do: "edit-#{@editing_type.id}", else: "new"}
            class="space-y-8"
          >
            <.card class="space-y-4">
              <.section_header
                id={editor_title_id()}
                icon="hero-squares-2x2"
                title={
                  if @editing_type,
                    do: dgettext("dashboard_integrations", "Edit Meeting Type"),
                    else: dgettext("dashboard_integrations", "Add Meeting Type")
                }
              >
                <:actions>
                  <.icon_button
                    icon="hero-x-mark"
                    label={dgettext("dashboard_integrations", "Close")}
                    phx-click={if @editing_type, do: "close_edit_overlay", else: "toggle_add_form"}
                    phx-target={@myself}
                  />
                </:actions>
              </.section_header>

              <%!-- An invitation-only type is booked through its invitation
                    links, not a direct link anyone can use. --%>
              <.live_component
                :if={@editing_type && @editing_type.invitation_only}
                module={InvitationsComponent}
                id={"invitations-#{@editing_type.id}"}
                meeting_type={@editing_type}
                profile={@profile}
                current_user_id={@current_user.id}
                time_format={@time_format}
                unbookable_reason={@unbookable_reason}
              />

              <%!-- Direct booking link, always at hand while editing (needs a username) --%>
              <div
                :if={@editing_type && not @editing_type.invitation_only && booking_base_url(@profile)}
                class="space-y-2"
              >
                <div class="flex flex-wrap items-center gap-2">
                  <.input
                    type="text"
                    readonly
                    aria-label={dgettext("dashboard_integrations", "Direct booking link")}
                    value={type_url(assigns, @editing_type)}
                    class="font-mono flex-1 min-w-[12rem]"
                  />
                  <.action_button
                    variant={:secondary}
                    id={"copy-booking-link-#{@editing_type.id}"}
                    phx-hook="CopyOnClick"
                    phx-click="booking_link_copied"
                    phx-target={@myself}
                    disabled={@unbookable_reason != nil}
                    tooltip={@unbookable_reason}
                    data-copy-text={
                      if(is_nil(@unbookable_reason), do: type_url(assigns, @editing_type))
                    }
                    data-copy-feedback={dgettext("dashboard_integrations", "Booking link copied!")}
                  >
                    {dgettext("dashboard_integrations", "Copy")}
                  </.action_button>
                  <.action_button
                    type="button"
                    variant={:secondary}
                    phx-click="open_slug_modal"
                    phx-target={@myself}
                  >
                    {dgettext("dashboard_integrations", "Change link")}
                  </.action_button>
                </div>
                <p :if={is_nil(@unbookable_reason)} class="text-token-sm text-tymeslot-500">
                  {dgettext(
                    "dashboard_integrations",
                    "Anyone with this link can book this meeting type directly, without seeing your other meeting types."
                  )}
                </p>
              </div>
            </.card>

            <%!-- One form for both adding and editing. `form_id` is fixed
                  when the form opens and survives creation, so a new
                  meeting type switches to edit mode in place. --%>
            <.live_component
              module={MeetingTypeForm}
              id={@form_id}
              type={@editing_type}
              is_edit={!!@editing_type}
              video_integrations={@video_integrations}
              venues={@venues}
              calendar_integrations={@calendar_integrations}
              parent_myself={@myself}
              current_user={@current_user}
              client_ip={@client_ip}
              user_agent={@user_agent}
              custom_questions_allowed={@custom_questions_allowed}
              group_bookings_allowed={@group_bookings_allowed}
              recurring_bookings_allowed={@recurring_bookings_allowed}
              booking_redirect_allowed={@booking_redirect_allowed}
              username={@profile.username}
              booking_pages={@booking_pages}
              page_memberships={@page_memberships}
              pages_editable={@pages_editable}
              profile={@profile}
            />

            <BookingLinkModal.booking_link_modal
              show={@show_slug_modal}
              meeting_type={@slug_modal_data}
              slug_draft={@slug_draft}
              base_url={type_base_url(assigns, @slug_modal_data)}
              myself={@myself}
            />
          </div>
        <% else %>
          <%!-- Normal View --%>
          <div class="space-y-10">
            <%!-- Meeting Types Section --%>
            <div class="space-y-6">
              <MeetingTypesListComponent.meeting_types_section
                meeting_types={Enum.reject(@meeting_types, &OneOffEvents.one_off?/1)}
                show_add_form={@show_add_form}
                editing_type={@editing_type}
                currency={@payment_currency}
                venues={@venues}
                group_bookings_allowed={@group_bookings_allowed}
                next_dates={@next_dates}
                timezone={(@profile && @profile.timezone) || "Etc/UTC"}
                time_format={@time_format}
                payments_access={@payments_access}
                username={@profile.username}
                booking_pages={@booking_pages}
                page_memberships={@page_memberships}
                parent_myself={@myself}
              />
            </div>

            <EventsListComponent.events_section
              events={@events}
              booking_base_url={booking_base_url(@profile)}
              link_paths={event_link_paths(@profile, @events, @booking_pages, @page_memberships)}
              timezone={(@profile && @profile.timezone) || "Etc/UTC"}
              time_format={@time_format}
              venues={@venues}
              group_bookings_allowed={@group_bookings_allowed}
              payments_access={@payments_access}
              parent_myself={@myself}
            />

            <%!-- Scheduling Settings --%>
            <div>
              <.live_component
                module={SchedulingSettingsComponent}
                id="scheduling-settings"
                profile={@profile}
                client_ip={@client_ip}
                user_agent={@user_agent}
              />
            </div>
          </div>

          <%!-- Delete Meeting Type Modal --%>
          <DeleteMeetingTypeModal.delete_meeting_type_modal
            show={@show_delete_meeting_type_modal}
            meeting_type={@delete_meeting_type_modal_data}
            sign_ups={@delete_sign_ups}
            seat_refunds={@delete_seat_refunds}
            myself={@myself}
          />
        <% end %>
      </.dashboard_page>
    </div>
    """
  end

  # Why guests cannot book the type being edited, whose link is then not
  # offered to copy, or nil.
  defp unbookable_reason(%{editing_type: nil}), do: nil

  defp unbookable_reason(%{editing_type: type} = assigns),
    do: NotTakingBookings.reason(type, assigns.group_bookings_allowed, assigns.payments_access)

  # The public base of a meeting type's booking link, e.g. "https://host/alice".
  # Returns nil when the profile has no username yet (link UI is then hidden).
  defp booking_base_url(%{username: username}) when is_binary(username) and username != "" do
    Endpoint.url() <> "/" <> username
  end

  defp booking_base_url(_profile), do: nil

  # A meeting type's one booking address (`BookingPages.meeting_type_path/2`),
  # which lies under a page for a type only pages list, worked out from the
  # pages and listings already held rather than a query per render.
  defp type_url(assigns, type) do
    paths = type_paths(assigns.profile, [type], assigns.booking_pages, assigns.page_memberships)
    Endpoint.url() <> Map.fetch!(paths, type.id)
  end

  # Everything before the slug, for the link editor's prefix; none without a
  # username, since every address is under it.
  defp type_base_url(_assigns, nil), do: ""

  defp type_base_url(assigns, type) do
    if booking_base_url(assigns.profile),
      do: assigns |> type_url(type) |> Path.dirname(),
      else: ""
  end

  defp event_link_paths(profile, events, pages, memberships),
    do: type_paths(profile, Enum.map(events, & &1.type), pages, memberships)

  defp type_paths(%{username: _username} = profile, types, pages, memberships),
    do: BookingPages.meeting_type_paths(profile, types, pages, memberships)

  defp type_paths(_no_profile, _types, _pages, _memberships), do: %{}
end
