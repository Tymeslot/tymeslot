defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.LimitsSection do
  @moduledoc """
  Stateless function component for the meeting-type form's booking limits
  section.

  Three optional caps on how many bookings of this type the host accepts
  per day, week, and month; an empty field means no limit. The inputs are
  part of the surrounding meeting-type form (no nested form element); each
  change dispatches `update_booking_limits` back to the parent
  `MeetingTypeForm` (`@myself`), which owns the socket state and auto-save.

  A cap lower than what one series of this type can book in its period is
  pointed out (`series_notes`, from `SeriesHandlers.limit_notes/2`, empty
  while the series is paused), never refused: the series section says the
  same. The caps do not apply to fixed dates booked as one package
  (`package`), and a line says so.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Validation.Constraints
  alias TymeslotWeb.Dashboard.MeetingSettings.Components.BookingLimitFields
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.SeriesSection
  alias TymeslotWeb.Live.Shared.FormValidationHelpers

  attr :booking_limits, :map, required: true
  attr :form_errors, :map, default: %{}
  attr :week_start, :atom, required: true, values: [:monday, :sunday]
  attr :series_notes, :list, default: [], doc: "The series' booking-limit conflicts, worded"

  attr :package, :boolean,
    default: false,
    doc: "whether its fixed dates are booked as one package"

  attr :myself, :any, required: true

  @spec limits_section(map()) :: Phoenix.LiveView.Rendered.t()
  def limits_section(assigns) do
    ~H"""
    <section class="space-y-4">
      <.subsection_header
        id="meeting-type-booking-limits-heading"
        icon="hero-adjustments-horizontal"
        title={dgettext("dashboard_meeting_form", "Booking limits")}
        description={
          dgettext(
            "dashboard_meeting_form",
            "Cap how many bookings of this type you accept. Leave a field empty for no limit."
          )
        }
      />

      <.card variant={:flat} padding={:sm}>
        <BookingLimitFields.booking_limit_fields
          id="meeting-type-booking-limits"
          labelledby="meeting-type-booking-limits-heading"
          as="meeting_type"
          day={@booking_limits["max_bookings_per_day"]}
          week={@booking_limits["max_bookings_per_week"]}
          month={@booking_limits["max_bookings_per_month"]}
          week_start={@week_start}
          errors={errors(@form_errors)}
          phx-change="update_booking_limits"
          phx-debounce="500"
          phx-target={@myself}
        />
      </.card>

      <SeriesSection.note :if={@package} variant={:info} testid="package-limits">
        {dgettext(
          "dashboard_meeting_fixed_dates",
          "These limits don't apply to a package. Its participant limit caps the bookings."
        )}
      </SeriesSection.note>

      <SeriesSection.note
        :for={note <- @series_notes}
        variant={:warning}
        testid="limits-series-conflict"
      >
        {note}
      </SeriesSection.note>
    </section>
    """
  end

  defp errors(form_errors) do
    Map.new(
      Constraints.booking_limit_fields(),
      &{&1, FormValidationHelpers.field_errors(form_errors, &1)}
    )
  end
end
