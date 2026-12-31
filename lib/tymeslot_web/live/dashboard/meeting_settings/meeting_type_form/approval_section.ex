defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.ApprovalSection do
  @moduledoc """
  Stateless function component for the meeting-type form's Approval section.

  Renders the toggle that decides whether bookings on this meeting type are
  confirmed on submission or held for the host to answer, plus the window they
  have to answer in.

  The window input only appears once approval is on, because a window with no
  gate to apply to is a setting that does nothing. Both dispatch back to the
  parent `MeetingTypeForm` (`@myself`), which owns the socket state and
  auto-save.

  Approval and group bookings are mutually exclusive: while group bookings are
  on, the toggle renders disabled with a hint, the parent guards the event
  server-side and the changeset enforces the rule. Turning approval off is
  never blocked.

  The copy is deliberate about what the invitee sees: a host turning this on is
  changing what their booking page promises, and the two emails are the visible
  half of that change.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Validation.Constraints

  attr :requires_approval, :boolean, required: true
  attr :group_bookings_enabled, :boolean, default: false
  attr :approval_window_hours, :any, default: nil
  attr :errors, :list, default: []
  attr :myself, :any, required: true

  @spec approval_section(map()) :: Phoenix.LiveView.Rendered.t()
  def approval_section(assigns) do
    assigns =
      assigns
      |> assign(:window_range, Constraints.approval_window_hours_range())
      |> assign(
        :toggle_disabled,
        assigns.group_bookings_enabled and not assigns.requires_approval
      )

    ~H"""
    <section class="space-y-4">
      <.subsection_header
        icon="hero-inbox-arrow-down"
        title={dgettext("dashboard_meeting_form", "Approval")}
      />

      <.setting_row
        id="requires-approval-toggle"
        label={dgettext("dashboard_meeting_form", "Confirm each booking myself")}
        description={
          dgettext(
            "dashboard_meeting_form",
            "Invitees get a \"request received\" email instead of a confirmation, and the slot is held so nobody else can take it. They get the confirmation and the calendar invite once you accept."
          )
        }
        checked={@requires_approval}
        disabled={@toggle_disabled}
        on_change="toggle_requires_approval"
        target={@myself}
        data-testid="requires-approval-toggle"
      >
        <:disabled_reason>
          {dgettext("dashboard_meeting_form", "Turn off group bookings to require approval.")}
        </:disabled_reason>
      </.setting_row>

      <.card :if={@requires_approval} variant={:flat} padding={:sm} class="space-y-2">
        <label class="label" for="approval-window-hours">
          {dgettext("dashboard_meeting_form", "Answer within")}
        </label>

        <%!-- The error wraps under the input, inside its width, so the unit
              keeps to an input's height (h-12) at the top. --%>
        <div class="flex items-start gap-3">
          <.input
            type="number"
            id="approval-window-hours"
            name="meeting_type[approval_window_hours]"
            class="w-64 min-w-0"
            value={@approval_window_hours}
            min={@window_range.first}
            max={@window_range.last}
            step="1"
            placeholder={Constraints.default_approval_window_hours()}
            errors={@errors}
            phx-change="update_approval_window"
            phx-debounce="500"
            phx-target={@myself}
            data-testid="approval-window-hours"
          />
          <span class="flex h-12 items-center text-token-sm text-tymeslot-600">
            {dngettext(
              "dashboard_meeting_form",
              "hour",
              "hours",
              @approval_window_hours || Constraints.default_approval_window_hours()
            )}
          </span>
        </div>

        <p class="text-token-sm text-tymeslot-500">
          {dgettext(
            "dashboard_meeting_form",
            "If you don't answer in time the request lapses, the slot is released, and the invitee is told. Silence never confirms a booking. Leave blank to use %{default} hours.",
            default: Constraints.default_approval_window_hours()
          )}
        </p>
      </.card>
    </section>
    """
  end
end
