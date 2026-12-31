defmodule TymeslotWeb.Dashboard.Calendar.PanelNewForm do
  @moduledoc """
  The side panel's "New event" form: the draft's fields in one form whose
  changes update the draft (`panel:draft_change`) and whose submit either
  adds a guest or creates the event (`panel:draft_submit`, by `intent`).
  The Create button names what it will do: "Create and invite" when the
  draft has guests, who are emailed once it is created.

  With a guest, the form offers to send the draft as a Tymeslot meeting
  (`PanelMeetingFields`, `PanelMeeting`). A meeting has times, is busy and
  takes its place from its own fields, so All day, Show as, Place and the
  event's reminders (`PanelNewReminders`) give way to the meeting's fields
  while it is ticked, and Notes becomes the
  note to the guests.

  A plain event can repeat (`PanelNewRepeat`): a common pattern named for
  its start, or one set in the repeat editor behind Custom…, so the series
  is created at once.

  Without a calendar to write to, only a Tymeslot meeting can be made: its
  calendar is none (Tymeslot only), Repeat, which only an event has, gives
  way, and for anything else Create is off beside a note that says why.

  Without guests, and on a plan with group bookings, it offers to make the
  draft a group event instead (`PanelGroupEventFields`, `PanelGroupEvent`).
  While that is ticked, the fields a sign-up event has no use for (All day,
  Show as, Place, Video, Guests) give way to its own, and Notes becomes the
  event's description.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Timezones
  alias Tymeslot.Venues
  alias TymeslotWeb.Components.Calendar.RecurrenceEditor
  alias TymeslotWeb.Dashboard.Calendar.PanelCalendarField
  alias TymeslotWeb.Dashboard.Calendar.PanelGroupEvent
  alias TymeslotWeb.Dashboard.Calendar.PanelGroupEventFields
  alias TymeslotWeb.Dashboard.Calendar.PanelGuestsField
  alias TymeslotWeb.Dashboard.Calendar.PanelMeeting
  alias TymeslotWeb.Dashboard.Calendar.PanelMeetingFields
  alias TymeslotWeb.Dashboard.Calendar.PanelNewGuests
  alias TymeslotWeb.Dashboard.Calendar.PanelNewReminders
  alias TymeslotWeb.Dashboard.Calendar.PanelVideoField
  alias TymeslotWeb.Dashboard.CalendarEditMessages

  attr :values, :map, required: true, doc: "the typed values (`panel.form`)"
  attr :saving, :boolean, required: true
  attr :calendar_choices, :list, required: true
  attr :video_integrations, :list, required: true
  attr :guest_form_key, :integer, required: true
  attr :surface, :any, required: true
  attr :group_allowed, :boolean, default: false
  attr :venues, :list, default: []
  attr :reminder_picker, :map, default: nil, doc: "the meeting's `ReminderPickerState`"
  attr :locales, :list, required: true, doc: "the languages a meeting's emails may be written in"
  attr :timezone, :string, default: "Etc/UTC", doc: "the zone the form's times are in"

  attr :calendar_timezone, :string,
    default: nil,
    doc: "the zone the calendar shows times in; the form names its own when they differ"

  attr :has_accounts, :boolean, default: false, doc: "whether any calendar account is connected"
  attr :guest_error, :string, default: nil, doc: "why the last guest address was not added"
  attr :provider, :string, default: nil, doc: "the provider of the draft's calendar"
  attr :repeat, :map, default: nil, doc: "the Repeat field, from `PanelNewRepeat.field/4`"

  @spec new_form(map()) :: Phoenix.LiveView.Rendered.t()
  def new_form(assigns) do
    group = PanelGroupEvent.on?(assigns.group_allowed, assigns.values)

    assigns =
      assign(assigns,
        shown_end: shown_end(assigns.values),
        meeting: PanelMeeting.on?(assigns.values) and not group,
        group: group,
        group_offered:
          assigns.calendar_choices != [] and
            PanelGroupEvent.offered?(assigns.group_allowed, assigns.values),
        timed: PanelMeeting.on?(assigns.values) or group,
        # Without a calendar to write to only a Tymeslot meeting can be made.
        blocked: assigns.calendar_choices == [] and not PanelMeeting.on?(assigns.values)
      )

    ~H"""
    <form
      novalidate
      id="calendar-panel-new-form"
      class="space-y-4"
      phx-change="panel:draft_change"
      phx-submit="panel:draft_submit"
      phx-target={@surface}
    >
      <.input
        id="calendar-panel-new-title"
        name="title"
        value={@values["title"]}
        label={dgettext("dashboard_calendar_editing", "Title")}
        placeholder={dgettext("dashboard_calendar_editing", "New event")}
        data-panel-focus="true"
      />
      <div
        :if={!@timed}
        class="flex min-h-11 items-center sm:min-h-0 [&_label]:min-h-11 [&_label]:items-center sm:[&_label]:min-h-0"
      >
        <.input
          type="checkbox"
          class="grow"
          id="calendar-panel-new-all-day"
          name="all_day"
          value={@values["all_day"]}
          label={dgettext("dashboard_calendar_editing", "All day")}
        />
      </div>
      <%!-- A date and time does not fit half the panel's width: one per row. --%>
      <div
        id="calendar-panel-new-span"
        class={["grid gap-2", if(@values["all_day"], do: "grid-cols-2", else: "grid-cols-1")]}
      >
        <.date_picker
          :if={@values["all_day"]}
          id="calendar-panel-new-start"
          name="start"
          value={@values["start"]}
          label={dgettext("dashboard_calendar_editing", "Starts")}
        />
        <.datetime_picker
          :if={!@values["all_day"]}
          id="calendar-panel-new-start"
          name="start"
          value={@values["start"]}
          label={dgettext("dashboard_calendar_editing", "Starts")}
        />
        <.date_picker
          :if={@values["all_day"]}
          id="calendar-panel-new-end"
          name="end"
          value={@shown_end}
          label={dgettext("dashboard_calendar_editing", "Ends")}
        />
        <.datetime_picker
          :if={!@values["all_day"]}
          id="calendar-panel-new-end"
          name="end"
          value={@shown_end}
          label={dgettext("dashboard_calendar_editing", "Ends")}
        />
      </div>
      <p
        :if={@calendar_timezone not in [nil, @timezone] and !@values["all_day"]}
        id="calendar-panel-new-timezone"
        role="status"
        class="text-token-xs text-tymeslot-600"
      >
        {dgettext(
          "dashboard_calendar_editing",
          "Times in this form are in %{timezone}, your time zone when you opened it.",
          timezone: Timezones.format(@timezone)
        )}
      </p>
      <%!-- Only a plain event repeats, and without a calendar to write to
            there is none to make. --%>
      <div
        :if={@repeat && !@meeting && !@group && @calendar_choices != []}
        id="calendar-panel-new-repeat"
        class="space-y-1"
      >
        <.select
          id="calendar-panel-new-repeat-preset"
          name="repeat"
          label={dgettext("dashboard_calendar_editing", "Repeat")}
          value={@repeat.current}
          options={@repeat.options}
          disabled={not @repeat.writable}
        />
        <p
          :if={@repeat.summary}
          id="calendar-panel-new-repeat-summary"
          class="text-token-xs text-tymeslot-500"
        >
          {@repeat.summary}
        </p>
        <p :if={not @repeat.writable} class="text-token-xs text-tymeslot-500">
          {CalendarEditMessages.repeat_refusal(:not_supported)}
        </p>
        <RecurrenceEditor.recurrence_editor
          :if={@repeat.current == "custom" and @repeat.writable}
          embedded
          recurrence_rule={@repeat.rule}
          timezone={@repeat.timezone}
          start={@repeat.start}
          myself={@surface}
          key="panel-new-repeat"
          change_event="panel:draft_change"
        />
      </div>
      <PanelCalendarField.calendar_field
        :if={@calendar_choices != []}
        choices={@calendar_choices}
        value={@values["calendar"]}
      />
      <PanelCalendarField.no_calendar
        :if={@calendar_choices == []}
        meeting={@meeting}
        has_accounts={@has_accounts}
      />
      <div :if={!@meeting and !@group}>
        <.select
          id="calendar-panel-new-free"
          name="free"
          label={dgettext("dashboard_calendar_editing", "Show as")}
          value={to_string(@values["free"])}
          options={[
            {dgettext("dashboard_calendar_editing", "Busy"), "false"},
            {dgettext("dashboard_calendar_editing", "Free"), "true"}
          ]}
        />
        <p class="mt-1 text-token-xs text-tymeslot-500">
          {if @values["free"],
            do: dgettext("dashboard_calendar_editing", "Guests can book this time"),
            else: dgettext("dashboard_calendar_editing", "Guests can't book this time")}
        </p>
      </div>
      <.select
        :if={!@meeting and !@group and @venues != []}
        id="calendar-panel-new-venue"
        name="location_venue"
        label={dgettext("dashboard_calendar_editing", "Saved location")}
        prompt={dgettext("dashboard_calendar_editing", "None, or type a place")}
        options={Enum.map(@venues, &{Venues.display(&1), to_string(&1.id)})}
        value={@values["location_venue"]}
      />
      <.input
        :if={!@meeting and !@group and @values["location_venue"] in [nil, ""]}
        id="calendar-panel-new-location"
        name="location"
        value={@values["location"]}
        label={dgettext("dashboard_calendar_editing", "Place")}
      />
      <PanelVideoField.video_choice
        :if={!@group}
        video_integrations={@video_integrations}
        value={@values["video_integration_id"]}
      />
      <PanelNewReminders.field
        :if={!@meeting and !@group}
        values={@values}
        provider={@provider}
        surface={@surface}
      />
      <PanelGuestsField.draft_guests
        :if={!@group}
        guests={@values["guests"]}
        names={@values["guest_names"] || %{}}
        typed={@values["guest_email"]}
        full={PanelNewGuests.full?(@values)}
        error={@guest_error}
        form_key={@guest_form_key}
        surface={@surface}
      />
      <PanelMeetingFields.meeting_fields
        :if={!@group}
        values={@values}
        venues={@venues}
        reminder_picker={@reminder_picker}
        locales={@locales}
        surface={@surface}
      />
      <PanelGroupEventFields.group_event_fields
        :if={@group_offered}
        values={@values}
        on={@group}
        venues={@venues}
        video_integrations={@video_integrations}
        timezone={@timezone}
      />
      <div>
        <.input
          type="textarea"
          id="calendar-panel-new-description"
          name="description"
          value={@values["description"]}
          label={notes_label(@meeting, @group)}
          placeholder={notes_placeholder(@meeting)}
          maxlength={@meeting && MeetingSchema.organizer_note_max_length()}
        />
        <p :if={@meeting} class="mt-1 text-token-xs text-tymeslot-500">
          {dgettext(
            "dashboard_calendar_events",
            "Included in the invitation and on the calendar entry."
          )}
        </p>
      </div>
      <%!-- Enter in a field submits with the form's first submit button,
            the guest field's Add, which adds the typed guest and never
            creates. Where that field gives way (a group event, a meeting at
            its guest limit) this disabled stand-in comes first instead, so
            Enter does nothing rather than create. --%>
      <.action_button
        :if={@group or PanelNewGuests.full?(@values)}
        id="calendar-panel-new-enter"
        type="submit"
        disabled
        class="hidden"
        aria-hidden="true"
        tabindex="-1"
      >
        {dgettext("dashboard_calendar_editing", "Add")}
      </.action_button>
      <%!-- Wraps where the labels are longer than the panel is wide, as
            "Create and invite" is in some languages, rather than pushing
            Cancel out of view. --%>
      <div class="flex flex-wrap justify-end gap-2 border-t border-tymeslot-100 pt-3">
        <.action_button
          id="calendar-panel-new-cancel"
          type="button"
          variant={:secondary}
          phx-click="panel:draft_cancel"
          phx-target={@surface}
        >
          {dgettext("dashboard_calendar_editing", "Cancel")}
        </.action_button>
        <.action_button
          id="calendar-panel-create"
          type="submit"
          name="intent"
          value="create"
          variant={:primary}
          disabled={@saving or @blocked}
          aria-describedby={@blocked && "calendar-panel-calendar-note"}
        >
          {if @group or not PanelMeeting.guests?(@values),
            do: dgettext("dashboard_calendar_editing", "Create"),
            else: dgettext("dashboard_calendar_editing", "Create and invite")}
        </.action_button>
      </div>
    </form>
    """
  end

  defp notes_label(true, _group), do: dgettext("dashboard_calendar_events", "Note to the guest")

  defp notes_label(_meeting, true),
    do: dgettext("dashboard_group_events", "Description (optional)")

  defp notes_label(_meeting, _group), do: dgettext("dashboard_calendar_editing", "Notes")

  defp notes_placeholder(true),
    do: dgettext("dashboard_calendar_events", "An agenda, or anything to bring or prepare")

  defp notes_placeholder(false), do: nil

  # The all-day form shows the last day; the draft holds the exclusive end.
  defp shown_end(%{"all_day" => true, "end" => last}) when is_binary(last) do
    case Date.from_iso8601(last) do
      {:ok, date} -> date |> Date.add(-1) |> Date.to_iso8601()
      _invalid -> last
    end
  end

  defp shown_end(values), do: values["end"]
end
