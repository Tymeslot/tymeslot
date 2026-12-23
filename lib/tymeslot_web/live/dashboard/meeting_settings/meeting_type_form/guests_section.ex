defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.GuestsSection do
  @moduledoc """
  Stateless function component for the meeting-type form's Guests section.

  Renders the "allow guests" toggle and, with guests on, how a booking names
  them: by email, where each guest receives a confirmation email with an RSVP
  link, or by number, where the booker only says how many people are coming.
  The controls dispatch their events back to the parent `MeetingTypeForm`
  (`@myself`), which owns the socket state and auto-save.

  With guests on, the host can also limit how many one booking may bring
  (`MeetingTypeForm.GuestLimit`). On a group type the section says that
  each guest takes one of the time's seats. Fixed dates booked as one package
  (`package`) take no guests, so a line saying so stands in for the controls,
  and the settings are kept for when the dates are booked one by one again.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Validation.Constraints
  alias TymeslotWeb.Dashboard.MeetingSettings.Helpers
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.GuestLimit
  alias TymeslotWeb.Live.Shared.FormValidationHelpers

  attr :allow_guests, :boolean, required: true
  attr :guest_mode, :atom, default: :email, values: [:email, :number]
  attr :guest_limit, :integer, default: nil, doc: "the type's own limit, nil while off"
  attr :group_bookings_enabled, :boolean, default: false

  attr :package, :boolean,
    default: false,
    doc: "whether its fixed dates are booked as one package"

  attr :form_errors, :map, default: %{}
  attr :myself, :any, required: true

  @spec guests_section(map()) :: Phoenix.LiveView.Rendered.t()
  def guests_section(%{package: true} = assigns) do
    ~H"""
    <section class="space-y-4">
      <.subsection_header
        icon="hero-user-group"
        title={dgettext("dashboard_meeting_guests", "Guests")}
      />
      <p class="text-token-sm text-tymeslot-600" data-testid="package-guests">
        {dgettext(
          "dashboard_meeting_guests",
          "Each person books the package for themselves, so guests can't be added."
        )}
      </p>
    </section>
    """
  end

  def guests_section(assigns) do
    assigns = assign(assigns, :max_guests, GuestLimit.effective(assigns.guest_limit))

    ~H"""
    <section class="space-y-4">
      <.subsection_header
        icon="hero-user-group"
        title={dgettext("dashboard_meeting_guests", "Guests")}
      />

      <.setting_row
        id="allow-guests-toggle"
        label={
          dgettext(
            "dashboard_meeting_guests",
            "Let invitees add up to %{max_guests} guests to this meeting",
            max_guests: @max_guests
          )
        }
        checked={@allow_guests}
        on_change="toggle_allow_guests"
        target={@myself}
      />

      <div :if={@allow_guests} class="space-y-2">
        <.segmented_control
          id="guest-mode"
          value={to_string(@guest_mode)}
          on_change="change_guest_mode"
          param="mode"
          target={@myself}
          aria_label={dgettext("dashboard_meeting_guests", "What invitees give for their guests")}
        >
          <:option value="email" label={dgettext("dashboard_meeting_guests", "Email addresses")} />
          <:option value="number" label={dgettext("dashboard_meeting_guests", "Just a number")} />
        </.segmented_control>
        <p class="text-token-sm text-tymeslot-600" data-testid="guest-mode-hint">
          {guest_mode_hint(@guest_mode)}
        </p>
      </div>

      <p
        :if={@allow_guests and @group_bookings_enabled}
        class="text-token-sm text-tymeslot-600"
        data-testid="guests-take-seats"
      >
        {dgettext(
          "dashboard_meeting_guests",
          "Each guest takes one of the time's seats, as the booker does."
        )}
      </p>

      <div :if={@allow_guests} class="space-y-3">
        <.setting_row
          id="guest-limit-toggle"
          label={dgettext("dashboard_meeting_guests", "Set the guests per booking")}
          description={
            dngettext(
              "dashboard_meeting_guests",
              "Without a number of your own, each booking may bring up to %{count} guest. Set one to allow fewer, or up to %{max}.",
              "Without a number of your own, each booking may bring up to %{count} guests. Set one to allow fewer, or up to %{max}.",
              Guests.default_booking_limit(),
              max: Guests.max_guests()
            )
          }
          checked={@guest_limit != nil}
          on_change="toggle_guest_limit"
          target={@myself}
        />

        <div :if={@guest_limit} class="max-w-xs">
          <.input
            type="number"
            name="meeting_type[guest_limit_input]"
            label={dgettext("dashboard_meeting_guests", "Guests per booking")}
            value={@guest_limit}
            min={Constraints.guests_per_booking_range().first}
            max={Constraints.guests_per_booking_range().last}
            step="1"
            phx-change="change_guest_limit"
            phx-debounce="500"
            phx-target={@myself}
            errors={
              FormValidationHelpers.field_errors(@form_errors, :max_guests_per_booking)
              |> Enum.map(&Helpers.format_errors/1)
            }
          />
        </div>
      </div>
    </section>
    """
  end

  defp guest_mode_hint(:email) do
    dgettext(
      "dashboard_meeting_guests",
      "Each guest is emailed a confirmation with their own link to accept or decline. You'll see every guest's response on your dashboard."
    )
  end

  defp guest_mode_hint(:number) do
    dgettext(
      "dashboard_meeting_guests",
      "Invitees only say how many people are coming, which suits families and groups. You see the number with the booking; the guests themselves are not emailed."
    )
  end
end
