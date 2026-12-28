defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.PlannedDatesEditor do
  @moduledoc """
  A group type's planned dates in the meeting-type form's fixed-dates
  section (`FixedDatesSection`): how they are booked (`PackageChoice`), the
  dates with their seats and when registration closes, and a row to plan
  another: a date, a time, an optional length of its own and an optional
  close of registration, all in the host's own time zone.

  An upcoming date is edited in place: moving it, or giving it another
  length, takes everyone booked on it along and tells them, and its
  registration close can move at any time up to its start. Cancelling a date
  with people booked on it asks first, and tells them through the same cancel
  path a group meeting always uses.

  While a package (`package`) is booked its dates can only be edited, and once
  one has started none can be added, so those controls make way for the line
  that says so (`PackageHandlers.status/2`).

  Events go to the parent `MeetingTypeForm` (`@myself`), which hands them to
  `SessionHandlers`.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Availability.SlotKey
  alias Tymeslot.Utils.LocaleFormat
  alias Tymeslot.Validation.Constraints
  alias TymeslotWeb.Components.CoreComponents.Buttons
  alias TymeslotWeb.Components.PaymentHelpers
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.InputZone
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.PackageChoice
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.PackageHandlers
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers
  alias TymeslotWeb.Themes.Shared.PackageParts

  attr :package, :boolean, required: true
  attr :dates_lock, :atom, required: true, doc: "`PackageDates.lock/2`'s answer"
  attr :package_conflict, :string, required: true
  attr :errors, :list, required: true
  attr :default_length, :integer, required: true
  attr :sessions, :list, required: true, doc: "`SessionHandlers.rows/1`"
  attr :timezone, :string, required: true
  attr :new_session, :map, required: true
  attr :session_error, :string, required: true
  attr :session_notice, :string, required: true
  attr :confirming_session_id, :string, required: true
  attr :confirming_seat_refunds, :map, required: true
  attr :editing_session, :map, required: true
  attr :form_id, :string, required: true
  attr :myself, :any, required: true

  @spec planned_dates_editor(map()) :: Phoenix.LiveView.Rendered.t()
  def planned_dates_editor(assigns) do
    assigns =
      assign(
        assigns,
        :status,
        if(assigns.package, do: PackageHandlers.status(assigns.sessions, assigns.dates_lock))
      )

    ~H"""
    <div class="space-y-4">
      <PackageChoice.package_choice
        package={@package}
        dates_lock={@dates_lock}
        conflict={@package_conflict}
        errors={@errors}
        form_id={@form_id}
        myself={@myself}
      />

      <PackageChoice.package_note :if={@package} status={@status} />

      <p class="text-token-sm text-tymeslot-600">
        {dgettext("dashboard_meeting_fixed_dates", "Times are in your time zone, %{timezone}.",
          timezone: @timezone
        )}
      </p>

      <p
        :if={@sessions == []}
        class="text-token-sm text-tymeslot-500 italic"
        data-testid="no-sessions"
      >
        {dgettext("dashboard_meeting_fixed_dates", "No dates planned yet.")}
      </p>

      <ul :if={@sessions != []} class="space-y-2">
        <li
          :for={session <- @sessions}
          class={[
            "flex flex-wrap items-center gap-x-3 gap-y-1 rounded-token-xl border border-tymeslot-100 bg-white px-3 py-2 text-token-sm",
            session.past? && "opacity-60"
          ]}
          data-testid="planned-session"
        >
          <span class="font-semibold text-tymeslot-800">
            {PackageParts.span_label(
              session.start_time,
              session.end_time,
              @timezone,
              &day_and_clock/2
            )}
          </span>
          <span class="text-tymeslot-600">
            {dgettext("dashboard_meeting_fixed_dates", "%{taken} of %{capacity} seats taken",
              taken: session.seats_taken,
              capacity: session.capacity
            )}
          </span>
          <span
            :if={session.seats_held > 0 and not session.past?}
            class="text-tymeslot-600"
            data-testid="session-seats-held"
          >
            {dngettext(
              "dashboard_meeting_fixed_dates",
              "%{count} seat on hold",
              "%{count} seats on hold",
              session.seats_held
            )}
          </span>
          <span
            :if={session.registration_closes_at && session.open?}
            class="text-tymeslot-600"
          >
            {dgettext("dashboard_meeting_fixed_dates", "registration until %{until_datetime}",
              until_datetime:
                session.registration_closes_at
                |> LocalizationHelpers.format_meeting_datetime(@timezone)
                |> LocaleFormat.with_article(:a, Gettext.get_locale(TymeslotWeb.Gettext))
            )}
          </span>
          <span
            :if={not session.past? and not session.open?}
            class="font-medium text-amber-700"
            data-testid="session-registration-closed"
          >
            {dgettext("dashboard_meeting_fixed_dates", "registration closed")}
          </span>

          <%= cond do %>
            <% session.past? -> %>
            <% @editing_session && @editing_session.id == session.id -> %>
              <.session_editor
                session={session}
                editing={@editing_session}
                timezone={@timezone}
                myself={@myself}
              />
            <% @confirming_session_id == session.id -> %>
              <span class="w-full text-token-sm text-red-700" role="alert">
                {dngettext(
                  "dashboard_meeting_fixed_dates",
                  "Cancel this date? %{count} person is booked and will be told.",
                  "Cancel this date? %{count} people are booked and will be told.",
                  session.participants,
                  count: session.participants
                )}
                <span
                  :if={@confirming_seat_refunds && @confirming_seat_refunds.count > 0}
                  data-testid="cancel-session-refunds"
                >
                  {dngettext(
                    "dashboard_meeting_fixed_dates",
                    "%{amount} paid by %{count} person is refunded in full.",
                    "%{amount} paid by %{count} people is refunded in full.",
                    @confirming_seat_refunds.count,
                    count: @confirming_seat_refunds.count,
                    amount: PaymentHelpers.format_totals(@confirming_seat_refunds.totals)
                  )}
                </span>
              </span>
              <.action_button
                size={:sm}
                variant={:danger}
                phx-click="cancel_session"
                phx-value-id={session.id}
                phx-target={@myself}
                data-testid="confirm-cancel-session"
              >
                {dgettext("dashboard_meeting_fixed_dates", "Cancel date")}
              </.action_button>
              <.action_button
                size={:sm}
                variant={:ghost}
                phx-click="keep_session"
                phx-target={@myself}
              >
                {dgettext("dashboard_meeting_fixed_dates", "Keep it")}
              </.action_button>
            <% true -> %>
              <Buttons.icon_button
                icon="hero-pencil-square"
                size={:sm}
                class="ml-auto"
                label={dgettext("dashboard_meeting_fixed_dates", "Edit this date")}
                phx-click="edit_session"
                phx-value-id={session.id}
                phx-target={@myself}
                data-testid="edit-session-button"
              />
              <Buttons.icon_button
                :if={@status not in [:booked, :held]}
                icon="hero-x-mark"
                variant={:danger}
                size={:sm}
                label={dgettext("dashboard_meeting_fixed_dates", "Cancel this date")}
                phx-click="remove_session"
                phx-value-id={session.id}
                phx-target={@myself}
                data-testid="remove-session"
              />
          <% end %>
        </li>
      </ul>

      <.clock_change_notice notice={@session_notice} testid="session-clock-change" />

      <div
        :if={@status not in [:booked, :held, :started]}
        class="flex flex-wrap items-end gap-3"
        data-testid="new-session"
      >
        <.date_picker
          id={"new-session-date-#{@form_id}"}
          name="session[date]"
          label={dgettext("dashboard_meeting_fixed_dates", "Date")}
          value={Map.get(@new_session, "date", "")}
          phx-change="update_session_input"
          phx-target={@myself}
        />
        <.time_picker
          id={"new-session-time-#{@form_id}"}
          name="session[time]"
          label={dgettext("dashboard_meeting_fixed_dates", "Time")}
          value={Map.get(@new_session, "time", "")}
          phx-change="update_session_input"
          phx-target={@myself}
        />
        <.input
          type="number"
          id={"new-session-length-#{@form_id}"}
          name="session[length]"
          label={dgettext("dashboard_meeting_fixed_dates", "Length in minutes (optional)")}
          value={Map.get(@new_session, "length", "")}
          placeholder={@default_length}
          min={Constraints.duration_minutes_range().first}
          max={Constraints.duration_minutes_range().last}
          step={Constraints.duration_step_minutes()}
          phx-change="update_session_input"
          phx-target={@myself}
        />
        <.datetime_picker
          id={"new-session-closes-#{@form_id}"}
          name="session[closes_at]"
          label={dgettext("dashboard_meeting_fixed_dates", "Registration closes (optional)")}
          value={Map.get(@new_session, "closes_at", "")}
          phx-change="update_session_input"
          phx-target={@myself}
        />
        <.action_button
          size={:sm}
          phx-click="add_session"
          phx-target={@myself}
          data-testid="add-session"
        >
          {dgettext("dashboard_meeting_fixed_dates", "Add date")}
        </.action_button>
        <InputZone.zone_note
          input={@new_session}
          host_timezone={@timezone}
          testid="new-session-timezone"
        />
      </div>
      <p :if={@session_error} class="form-error" data-testid="session-error">
        {@session_error}
      </p>
    </div>
    """
  end

  # The day in full, with its year: a host may plan dates far ahead.
  defp day_and_clock(at, timezone) do
    {:ok, local} = LocalizationHelpers.to_attendee_datetime(at, timezone)
    clock = local |> SlotKey.format() |> LocalizationHelpers.format_slot_label()
    "#{LocalizationHelpers.format_full_date_label(DateTime.to_date(local))}, #{clock}"
  end

  attr :session, :map, required: true
  attr :editing, :map, required: true
  attr :timezone, :string, required: true
  attr :myself, :any, required: true

  # One planned date opened for editing: its date, time, length and
  # registration close, saved together. A new time or length is told to
  # everyone booked on it.
  defp session_editor(assigns) do
    ~H"""
    <div class="flex w-full flex-wrap items-end gap-2" data-testid="edit-session">
      <.date_picker
        id={"edit-session-date-#{@session.id}"}
        name="session_edit[date]"
        label={dgettext("dashboard_meeting_fixed_dates", "Date")}
        value={@editing.input["date"]}
        phx-change="update_session_edit"
        phx-target={@myself}
      />
      <.time_picker
        id={"edit-session-time-#{@session.id}"}
        name="session_edit[time]"
        label={dgettext("dashboard_meeting_fixed_dates", "Time")}
        value={@editing.input["time"]}
        phx-change="update_session_edit"
        phx-target={@myself}
      />
      <.input
        type="number"
        id={"edit-session-length-#{@session.id}"}
        name="session_edit[length]"
        label={dgettext("dashboard_meeting_fixed_dates", "Length in minutes (optional)")}
        value={@editing.input["length"]}
        placeholder={@session.length}
        min={Constraints.duration_minutes_range().first}
        max={Constraints.duration_minutes_range().last}
        step={Constraints.duration_step_minutes()}
        phx-change="update_session_edit"
        phx-target={@myself}
      />
      <.datetime_picker
        id={"edit-session-closes_at-#{@session.id}"}
        name="session_edit[closes_at]"
        label={dgettext("dashboard_meeting_fixed_dates", "Registration closes")}
        value={@editing.input["closes_at"]}
        phx-change="update_session_edit"
        phx-target={@myself}
      />
      <.action_button
        size={:sm}
        phx-click="save_session_edit"
        phx-target={@myself}
        data-testid="save-session-edit"
      >
        {dgettext("dashboard_meeting_fixed_dates", "Save")}
      </.action_button>
      <.action_button
        size={:sm}
        variant={:ghost}
        phx-click="discard_session_edit"
        phx-target={@myself}
      >
        {dgettext("dashboard_meeting_fixed_dates", "Cancel")}
      </.action_button>
      <InputZone.zone_note
        input={@editing.input}
        host_timezone={@timezone}
        testid="edit-session-timezone"
      />
      <p class="w-full text-token-xs text-tymeslot-500">
        {dgettext(
          "dashboard_meeting_fixed_dates",
          "Leave the registration close empty to take sign-ups until the start. A time already past closes registration now."
        )}
        <span :if={@session.participants > 0}>
          {dngettext(
            "dashboard_meeting_fixed_dates",
            "Changing the date, time or length emails the %{count} person booked on it.",
            "Changing the date, time or length emails the %{count} people booked on it.",
            @session.participants,
            count: @session.participants
          )}
        </span>
      </p>
      <p :if={@editing.error} class="form-error w-full" role="alert">{@editing.error}</p>
    </div>
    """
  end

  attr :notice, :string, default: nil
  attr :testid, :string, required: true

  @doc """
  A time just saved other than as typed, because a clock change skips or
  repeats it: saved anyway, and said so under the list showing it. The
  offered times of a one-to-one type show it too.
  """
  @spec clock_change_notice(map()) :: Phoenix.LiveView.Rendered.t()
  def clock_change_notice(assigns) do
    ~H"""
    <p
      :if={@notice}
      class="flex items-start gap-1.5 text-token-sm font-medium text-amber-700"
      role="status"
      data-testid={@testid}
    >
      <.icon name="hero-information-circle" class="mt-0.5 h-4 w-4 shrink-0" />
      <span>{@notice}</span>
    </p>
    """
  end
end
