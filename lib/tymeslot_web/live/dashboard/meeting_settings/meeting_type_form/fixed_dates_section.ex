defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.FixedDatesSection do
  @moduledoc """
  Stateless function component for the meeting-type form's fixed dates
  (`Tymeslot.MeetingTypes.FixedDates`), shown under group bookings.

  A toggle switches the type from the times its availability schedule
  offers to dates its host chooses. What those are depends on group
  bookings:

    * on a one-to-one type, the exact times the host offers
      (`Tymeslot.MeetingTypes.OfferedTimes`), listed with a row to add one
      and a button to remove each. They are not meetings, so nothing asks
      first, and the toggle can be turned off at any time: the times are
      kept, unused, until it is turned on again. Events go to
      `OfferedTimeHandlers`.
    * on a group type, the sessions it plans and how they are booked, each
      on its own or all together as one package (`PlannedDatesEditor`).
      While upcoming dates are planned the toggle cannot be turned off: they
      would stay on the calendar and in people's diaries with nothing on the
      booking page to explain them, so the host cancels them first. A package
      someone has booked holds it on until those bookings are cancelled.

  A recurring series needs the schedule's times, so the toggle cannot be
  turned on while one is set up.

  Dates can only be planned on a saved type, since each one is a meeting of it.

  Events go to the parent `MeetingTypeForm` (`@myself`), which hands them to
  `SessionHandlers`.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias TymeslotWeb.Components.CoreComponents.Buttons
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.InputZone
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.PackageChoice
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.PlannedDatesEditor
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers

  attr :fixed_dates, :boolean, required: true
  attr :group, :boolean, required: true, doc: "whether group bookings are on"

  attr :series_conflict, :string,
    default: nil,
    doc: "`SeriesHandlers.setting_conflict/2`: why the series rules out turning this on"

  attr :is_edit, :boolean, required: true
  attr :offered_times, :list, default: [], doc: "`OfferedTimeHandlers.rows/1`"
  attr :new_offered_time, :map, default: %{}
  attr :offered_time_error, :string, default: nil

  attr :offered_time_notice, :string,
    default: nil,
    doc: "`InputTimes.clock_change_notice/2` for the time just added"

  attr :package, :boolean, default: false, doc: "whether the dates are booked as one package"
  attr :dates_lock, :atom, default: nil, doc: "`PackageDates.lock/2`'s answer"

  attr :package_conflict, :string,
    default: nil,
    doc: "`SeriesHandlers.package_conflict/1`: why the type cannot be a package"

  attr :errors, :list, default: [], doc: "why the dates' settings could not be saved, worded"
  attr :default_length, :integer, default: nil, doc: "the type's own length, in minutes"
  attr :sessions, :list, default: [], doc: "`SessionHandlers.rows/1`"
  attr :timezone, :string, required: true
  attr :new_session, :map, default: %{}
  attr :session_error, :string, default: nil

  attr :session_notice, :string,
    default: nil,
    doc: "`InputTimes.clock_change_notice/2` for the date just planned or moved"

  attr :confirming_session_id, :string, default: nil

  attr :confirming_seat_refunds, :map,
    default: nil,
    doc: "the paid seats cancelling that date refunds (`PlannedSessions.seat_refunds/1`)"

  attr :editing_session, :map,
    default: nil,
    doc:
      "the date being edited: `%{id, input, filled, error}`, `input` as the form posts it, with its zone (`InputZone`), and `filled` what the row was opened with"

  attr :form_id, :string, required: true
  attr :myself, :any, required: true

  @spec fixed_dates_section(map()) :: Phoenix.LiveView.Rendered.t()
  def fixed_dates_section(assigns) do
    assigns =
      assign(assigns,
        upcoming?: assigns.group and Enum.any?(assigns.sessions, &(not &1.past?)),
        package_lock: if(assigns.group and assigns.package, do: assigns.dates_lock)
      )

    ~H"""
    <section class="space-y-4" data-testid="fixed-dates-section">
      <.setting_row
        id={"fixed-dates-toggle-#{@form_id}"}
        label={dgettext("dashboard_meeting_fixed_dates", "Offer fixed dates only")}
        description={
          dgettext(
            "dashboard_meeting_fixed_dates",
            "Instead of times from the availability schedule, bookers choose from dates you set. With group bookings, each date is a session on your calendar at once. Without them, each is a time one person can book, as long as your calendar is free then."
          )
        }
        checked={@fixed_dates}
        disabled={
          if @fixed_dates, do: @upcoming? or @package_lock != nil, else: @series_conflict != nil
        }
        on_change="toggle_fixed_dates"
        target={@myself}
      >
        <:disabled_reason>
          <%= cond do %>
            <% not @fixed_dates -> %>
              {@series_conflict}
            <% @package_lock == :held -> %>
              {PackageChoice.held_reason()}
            <% @package_lock == :booked -> %>
              {dgettext(
                "dashboard_meeting_fixed_dates",
                "People have booked this package, so this can't be turned off."
              )}
            <% true -> %>
              {dgettext("dashboard_meeting_fixed_dates", "Cancel the planned dates to turn this off.")}
          <% end %>
        </:disabled_reason>
      </.setting_row>

      <p
        :if={@fixed_dates and not @is_edit}
        class="text-token-sm text-tymeslot-600"
        data-testid="fixed-dates-create-first"
      >
        {dgettext("dashboard_meeting_fixed_dates", "Create the meeting type to plan its dates.")}
      </p>

      <.offered_times_editor
        :if={@fixed_dates and @is_edit and not @group}
        offered_times={@offered_times}
        timezone={@timezone}
        new_offered_time={@new_offered_time}
        error={@offered_time_error}
        notice={@offered_time_notice}
        form_id={@form_id}
        myself={@myself}
      />

      <PlannedDatesEditor.planned_dates_editor
        :if={@fixed_dates and @is_edit and @group}
        package={@package}
        dates_lock={@dates_lock}
        package_conflict={@package_conflict}
        errors={@errors}
        default_length={@default_length}
        sessions={@sessions}
        timezone={@timezone}
        new_session={@new_session}
        session_error={@session_error}
        session_notice={@session_notice}
        confirming_session_id={@confirming_session_id}
        confirming_seat_refunds={@confirming_seat_refunds}
        editing_session={@editing_session}
        form_id={@form_id}
        myself={@myself}
      />

      <p :for={error <- @errors} :if={not (@fixed_dates and @is_edit and @group)} class="form-error">
        {error}
      </p>
    </section>
    """
  end

  attr :offered_times, :list, required: true
  attr :timezone, :string, required: true
  attr :new_offered_time, :map, required: true
  attr :error, :string, default: nil
  attr :notice, :string, default: nil
  attr :form_id, :string, required: true
  attr :myself, :any, required: true

  # A one-to-one type's offered times: each start, removable at once (a
  # booking of one is its own meeting and is not touched), and a row to add
  # another.
  defp offered_times_editor(assigns) do
    ~H"""
    <div class="space-y-3" data-testid="offered-times">
      <p class="text-token-sm text-tymeslot-600">
        {dgettext(
          "dashboard_meeting_fixed_dates",
          "Times are in your time zone, %{timezone}. A booked time stops being offered, and is offered again if that booking is cancelled.",
          timezone: @timezone
        )}
      </p>

      <p
        :if={@offered_times == []}
        class="text-token-sm text-tymeslot-500 italic"
        data-testid="no-offered-times"
      >
        {dgettext("dashboard_meeting_fixed_dates", "No times offered yet.")}
      </p>

      <ul :if={@offered_times != []} class="space-y-2">
        <li
          :for={offered_time <- @offered_times}
          class={[
            "flex items-center gap-3 rounded-token-xl border border-tymeslot-100 bg-white px-3 py-2 text-token-sm",
            offered_time.past? && "opacity-60"
          ]}
          data-testid="offered-time"
        >
          <span class="font-semibold text-tymeslot-800">
            {LocalizationHelpers.format_meeting_datetime(offered_time.starts_at, @timezone)}
          </span>
          <span
            :if={offered_time.status in [:too_soon, :too_far]}
            class="font-medium text-amber-700"
            data-testid="offered-time-out-of-reach"
          >
            {out_of_reach_label(offered_time.status)}
          </span>
          <Buttons.icon_button
            :if={not offered_time.past?}
            icon="hero-x-mark"
            variant={:danger}
            size={:sm}
            class="ml-auto"
            label={dgettext("dashboard_meeting_fixed_dates", "Remove this time")}
            phx-click="remove_offered_time"
            phx-value-id={offered_time.id}
            phx-target={@myself}
            data-testid="remove-offered-time"
          />
        </li>
      </ul>

      <PlannedDatesEditor.clock_change_notice notice={@notice} testid="offered-time-clock-change" />

      <div class="flex flex-wrap items-end gap-3" data-testid="new-offered-time">
        <.date_picker
          id={"new-offered-time-date-#{@form_id}"}
          name="offered_time[date]"
          label={dgettext("dashboard_meeting_fixed_dates", "Date")}
          value={Map.get(@new_offered_time, "date", "")}
          phx-change="update_offered_time_input"
          phx-target={@myself}
        />
        <.time_picker
          id={"new-offered-time-time-#{@form_id}"}
          name="offered_time[time]"
          label={dgettext("dashboard_meeting_fixed_dates", "Time")}
          value={Map.get(@new_offered_time, "time", "")}
          phx-change="update_offered_time_input"
          phx-target={@myself}
        />
        <.action_button
          size={:sm}
          phx-click="add_offered_time"
          phx-target={@myself}
          data-testid="add-offered-time"
        >
          {dgettext("dashboard_meeting_fixed_dates", "Add time")}
        </.action_button>
        <InputZone.zone_note
          input={@new_offered_time}
          host_timezone={@timezone}
          testid="new-offered-time-timezone"
        />
      </div>
      <p :if={@error} class="form-error" data-testid="offered-time-error">{@error}</p>
    </div>
    """
  end

  # Why an upcoming offered time cannot be booked yet, or any longer.
  defp out_of_reach_label(:too_soon),
    do: dgettext("dashboard_meeting_fixed_dates", "inside the minimum notice")

  defp out_of_reach_label(:too_far),
    do: dgettext("dashboard_meeting_fixed_dates", "beyond the booking window")
end
