defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.BookerChangesSection do
  @moduledoc """
  Stateless function component for the meeting-type form's toggle deciding
  whether invitees may cancel and reschedule on their own
  (`Tymeslot.MeetingTypes.BookerChanges`), on by default.

  While it is off, their emails leave out the cancel and reschedule links and
  the public pages ask them to contact the host, who keeps every action in
  the dashboard. The toggle dispatches `toggle_allow_booker_changes` back to
  the parent `MeetingTypeForm` (`@myself`), which owns the socket state and
  auto-save.

  While the type offers a series (`series`), a note says that turning it off
  leaves series bookings as they are: their sessions keep their own links.

  Each participant of a group type manages their own spot from the links in
  their emails, which the setting leaves as they are, so a group type renders
  it only while it is off, for the type's one-to-one bookings it still applies
  to. It then stays until the form is closed, so turning it on can be undone.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.SeriesSection

  attr :allow_booker_changes, :boolean, required: true

  attr :series, :boolean,
    default: false,
    doc: "Whether the type offers a series (one paused by the plan does not)"

  attr :myself, :any, required: true

  @spec booker_changes_section(map()) :: Phoenix.LiveView.Rendered.t()
  def booker_changes_section(assigns) do
    ~H"""
    <section class="space-y-4">
      <.subsection_header
        icon="hero-arrow-path"
        title={dgettext("dashboard_meeting_changes", "Changes by invitees")}
      />

      <.setting_row
        id="allow-booker-changes-toggle"
        label={
          dgettext("dashboard_meeting_changes", "Let invitees cancel and reschedule on their own")
        }
        description={
          dgettext(
            "dashboard_meeting_changes",
            "When this is off, their emails leave out the cancel and reschedule links, and those pages ask them to contact you instead. You can still cancel, or ask them to pick a new time, from your dashboard."
          )
        }
        checked={@allow_booker_changes}
        on_change="toggle_allow_booker_changes"
        target={@myself}
        data-testid="allow-booker-changes-toggle"
      />

      <SeriesSection.note
        :if={@series and not @allow_booker_changes}
        variant={:info}
        testid="booker-changes-series-note"
      >
        {dgettext(
          "dashboard_meeting_changes",
          "This applies to single bookings only. Invitees who book a series can still cancel and reschedule its sessions on their own."
        )}
      </SeriesSection.note>
    </section>
    """
  end
end
