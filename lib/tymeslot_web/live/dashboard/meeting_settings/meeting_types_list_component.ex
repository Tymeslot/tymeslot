defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypesListComponent do
  @moduledoc """
  Function components for rendering the Meeting Types add button, empty state,
  and the list of meeting type cards, emitting events to the parent via parent_myself.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.BookingPages
  alias TymeslotWeb.Dashboard.MeetingSettings.Card

  attr :meeting_types, :list, required: true
  attr :show_add_form, :boolean, default: false
  attr :editing_type, :any, default: nil
  attr :currency, :string, default: "eur"
  attr :venues, :list, default: []
  attr :group_bookings_allowed, :boolean, default: true
  attr :payments_access, :any, default: :ok, doc: "`PaymentAccess.host_access/2`"
  attr :next_dates, :map, default: %{}, doc: "fixed-date type id => its next open date, or nil"
  attr :timezone, :string, default: "Etc/UTC"
  attr :time_format, :string, default: "24h"
  attr :username, :string, default: nil
  attr :booking_pages, :list, default: []
  attr :page_memberships, :map, default: %{}
  attr :parent_myself, :any, required: true

  @spec meeting_types_section(map()) :: Phoenix.LiveView.Rendered.t()
  def meeting_types_section(assigns) do
    assigns = assign(assigns, :link_paths, link_paths(assigns))

    ~H"""
    <div>
      <%= if @meeting_types == [] && !@show_add_form do %>
        <.empty_state
          icon="hero-clock"
          size={:lg}
          title={dgettext("dashboard_meeting_types", "No meeting types configured yet")}
          description={
            dgettext(
              "dashboard_meeting_types",
              "Create meeting types to offer different appointment options"
            )
          }
        >
          <:action :if={!@editing_type}>
            <.add_meeting_type_button parent_myself={@parent_myself} />
          </:action>
        </.empty_state>
      <% else %>
        <div
          id="meeting-types-sortable-list"
          phx-hook="MeetingTypeSortable"
          data-target={@parent_myself}
          class="flex flex-col space-y-2"
        >
          <%= for type <- @meeting_types do %>
            <div draggable="true" data-meeting-type-id={type.id} class="cursor-move">
              <Card.meeting_type_card
                type={type}
                currency={@currency}
                venues={@venues}
                group_bookings_allowed={@group_bookings_allowed}
                next_date={Map.get(@next_dates, type.id, :not_fixed)}
                timezone={@timezone}
                time_format={@time_format}
                payments_access={@payments_access}
                unlisted={BookingPages.unlisted?(@page_memberships, type)}
                link_path={@link_paths[type.id]}
                myself={@parent_myself}
              />
            </div>
          <% end %>
        </div>
      <% end %>
    </div>
    """
  end

  attr :parent_myself, :any, required: true

  # Each type's one address, which can lie under a page, shown once the
  # profile has pages; without them every type is at `/<username>/<slug>`
  # and the "Unlisted" badge says the rest.
  defp link_paths(%{booking_pages: []}), do: %{}

  defp link_paths(assigns) do
    BookingPages.meeting_type_paths(
      %{username: assigns.username},
      assigns.meeting_types,
      assigns.booking_pages,
      assigns.page_memberships
    )
  end

  @doc """
  The button that opens the add form. The page header carries it once there
  are meeting types; with none yet, the empty state does. Full size, like
  the other pages' header actions (Add location, New poll).
  """
  @spec add_meeting_type_button(map()) :: Phoenix.LiveView.Rendered.t()
  def add_meeting_type_button(assigns) do
    ~H"""
    <.action_button
      id={add_button_id()}
      icon="hero-plus"
      phx-click="toggle_add_form"
      phx-target={@parent_myself}
    >
      {dgettext("dashboard_meeting_types", "Add Meeting Type")}
    </.action_button>
    """
  end

  @doc "The id of the button that opens the add form."
  @spec add_button_id() :: String.t()
  def add_button_id, do: "add-meeting-type-button"
end
