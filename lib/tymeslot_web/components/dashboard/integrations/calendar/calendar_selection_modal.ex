defmodule TymeslotWeb.Components.Dashboard.Integrations.Calendar.CalendarSelectionModal do
  @moduledoc """
  Modal for managing one connected calendar integration: what it is called,
  what colour its events are shown in, and for each of its calendars whether
  Tymeslot uses it and whether its busy time blocks the booking page.

  Hosts the calendar-selection chip grid. Surfacing it as an explicit "Manage
  calendars" action keeps the connection row itself flat.

  Stateless — `show` and the selected integration are owned by the parent
  `CalendarSettingsComponent`. Each control dispatches its event back to
  `@target` (`rename_integration`, `set_integration_colour`,
  `set_calendar_state`, `use_for_bookings`, and for an Exchange mailbox's
  main calendar `set_calendar_shown` and `set_calendar_blocking`); the parent
  reloads and re-renders this modal with the updated integration.

  A calendar bookings go to says so, and how many meeting types book into
  it, with a link to the meeting types, where each one's calendar is chosen.
  The default booking calendar, which takes the bookings of meeting types
  naming no calendar, is told apart from one a meeting type names, and on
  the integration that takes those bookings any other calendar that can take
  them offers to become the default ("Use for bookings").

  Each calendar is one of:

    * a booking calendar, which always shows and blocks (`Calendar.Blocking`);
    * shared as busy times only, which can be off or block, never shown;
    * an Exchange mailbox's main calendar, whose busy time stands for the
      whole mailbox: whether it blocks is chosen apart from whether it is
      shown, so switching it off never hides that it still blocks;
    * another Exchange folder, which cannot block at all;
    * a calendar of another person's mailbox an Exchange login lists, whose
      busy time stands for that mailbox: off, show only, or show and block;
    * any other calendar: off, show only, or show and block.

  For an Exchange integration it also hosts `DelegatedMailboxesSection`, where
  the other people's mailboxes the login lists are added and removed.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.DisplayHelpers
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Utils.UriUtils
  alias TymeslotWeb.Components.Dashboard.ColourSwatches
  alias TymeslotWeb.Components.Dashboard.Integrations.Calendar.DelegatedMailboxesSection

  @no_bookings %{ids: [], fallback?: false, default_id: nil, meeting_types: %{}}

  attr :id, :string, required: true
  attr :show, :boolean, default: false
  attr :integration, :map, default: nil, doc: "the integration being managed, or nil when closed"

  attr :booking_calendars, :map,
    default: nil,
    doc:
      "where the integration's bookings go (`Tymeslot.Integrations.Calendar.BookingCalendars`), or nil when closed"

  attr :rename_error, :string, default: nil
  attr :rename_value, :string, default: nil, doc: "the refused name, kept beside its error"
  attr :target, :any, required: true
  attr :current_user, :map, default: nil, doc: "the owner, for the mailboxes section"
  attr :on_cancel, JS, default: %JS{}

  @spec calendar_selection_modal(map()) :: Phoenix.LiveView.Rendered.t()
  def calendar_selection_modal(assigns) do
    calendar_list = (assigns.integration && assigns.integration.calendar_list) || []
    exchange? = assigns.integration && ProviderConfig.ews?(assigns.integration.provider)
    whole_mailbox? = exchange? && Blocking.mailbox_without_main?(assigns.integration)
    booking = assigns.booking_calendars || @no_bookings
    rows = Enum.map(calendar_list, &{&1, kind(&1, exchange?, booking.ids)})

    assigns =
      assign(assigns,
        rows: Enum.with_index(rows),
        booking: booking,
        choosable?:
          Enum.any?(rows, fn {calendar, kind} ->
            choosable?(assigns.integration, calendar, kind, booking)
          end),
        exchange?: exchange?,
        whole_mailbox?: whole_mailbox?,
        total_count: length(calendar_list),
        used_count: Enum.count(calendar_list, & &1.selected),
        # A mailbox listing no main calendar blocks as one, however many
        # folders it lists, beside any other person's mailbox that blocks.
        blocking_count:
          if(whole_mailbox?,
            do: 1 + Enum.count(calendar_list, &delegated_blocking?(assigns.integration, &1)),
            else: Enum.count(calendar_list, &Blocking.blocks?(assigns.integration, &1))
          )
      )

    ~H"""
    <div id={@id}>
      <TymeslotWeb.Components.CoreComponents.Modal.modal
        id={"#{@id}-modal"}
        show={@show}
        on_cancel={@on_cancel}
        size={:medium}
      >
        <%!-- The modal wraps this slot in its own heading, so it takes the
             title text alone: a nested heading is invalid, and the subtitle
             would otherwise land inside the dialog's accessible name. --%>
        <:header>{dgettext("dashboard_calendar_providers", "Manage calendars")}</:header>

        <div :if={@integration}>
          <form
            id={"#{@id}-rename"}
            phx-submit="rename_integration"
            phx-target={@target}
            class="mb-6 flex items-end gap-2"
            novalidate
          >
            <input type="hidden" name="integration_id" value={@integration.id} />
            <.input
              id={"#{@id}-name"}
              type="text"
              name="name"
              label={dgettext("dashboard_calendar_providers", "Name")}
              value={@rename_value || @integration.name}
              required
              maxlength="100"
              errors={List.wrap(@rename_error)}
              autocomplete="off"
              class="flex-1"
            />
            <.action_button type="submit" variant={:secondary}>
              {dgettext("dashboard_calendar_providers", "Rename")}
            </.action_button>
          </form>

          <div class="mb-6">
            <p class="label">
              {dgettext("dashboard_calendar_providers", "Colour")}
            </p>
            <p class="mb-2 text-token-sm text-tymeslot-500">
              {dgettext(
                "dashboard_calendar_providers",
                "How this calendar's events are shown in your Tymeslot calendar."
              )}
            </p>
            <ColourSwatches.colour_swatches
              selected={@integration.colour}
              event="set_integration_colour"
              target={@target}
              group_label={dgettext("dashboard_calendar_providers", "Colour")}
              values={%{"phx-value-integration_id" => @integration.id}}
            />
          </div>

          <.live_component
            :if={@exchange? && @current_user}
            module={DelegatedMailboxesSection}
            id={"#{@id}-mailboxes"}
            integration={@integration}
            current_user={@current_user}
          />

          <p class="mb-4 text-token-sm text-tymeslot-500">
            {dgettext(
              "dashboard_calendar_providers",
              "Choose which calendars Tymeslot uses, and which of them block times on your booking page."
            )}
          </p>

          <p
            :if={@booking.fallback?}
            id={"#{@id}-default-booking"}
            class="mb-4 text-token-sm text-tymeslot-500"
          >
            {dgettext(
              "dashboard_calendar_providers",
              "Meeting types that name no calendar book into your default booking calendar."
            )}
            <span :if={@choosable?}>
              {dgettext(
                "dashboard_calendar_providers",
                "Use for bookings makes another calendar the default for their future bookings. Meetings already booked stay where they are, and the previous default keeps blocking your availability until you change it."
              )}
            </span>
          </p>

          <div class="mb-3 flex items-center gap-2">
            <span
              id={"#{@id}-count"}
              class="text-token-2xs font-black uppercase tracking-widest text-tymeslot-500"
            >
              {dngettext(
                "dashboard_calendar_providers",
                "%{used} of %{count} calendar in use, %{blocking} blocking your availability",
                "%{used} of %{count} calendars in use, %{blocking} blocking your availability",
                @total_count,
                used: @used_count,
                count: @total_count,
                blocking: @blocking_count
              )}
            </span>
            <div class="h-px flex-1 bg-tymeslot-100"></div>
          </div>

          <div
            :if={@whole_mailbox?}
            id={"#{@id}-mailbox"}
            class="mb-2.5 flex flex-col gap-2 rounded-token-xl border border-tymeslot-100 bg-white px-3.5 py-3"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <span class="text-token-sm font-bold text-tymeslot-800">
                {dgettext("dashboard_calendar_providers", "Whole mailbox")}
              </span>
              <.calendar_badge>
                {dgettext("dashboard_calendar_providers", "Busy times block")}
              </.calendar_badge>
            </div>
            <p class="text-token-xs text-tymeslot-500">
              {dgettext(
                "dashboard_calendar_providers",
                "Exchange reports busy times for your whole mailbox, and they block your booking page. Refresh this connection to list your main calendar and choose there whether they do."
              )}
            </p>
          </div>

          <ul class="flex flex-col gap-2.5">
            <li
              :for={{{calendar, kind}, index} <- @rows}
              id={"#{@id}-calendar-#{index}"}
              data-calendar-id={calendar.id}
              class="flex flex-col gap-2 rounded-token-xl border border-tymeslot-100 bg-white px-3.5 py-3"
            >
              <div class="flex flex-wrap items-center justify-between gap-2">
                <div class="flex min-w-0 flex-wrap items-center gap-2">
                  <div
                    :if={calendar.color}
                    class="h-2.5 w-2.5 shrink-0 rounded-token-full ring-2 ring-white"
                    style={"background-color: #{calendar.color}"}
                  />
                  <span class="truncate text-token-sm font-bold text-tymeslot-800">
                    {DisplayHelpers.extract_calendar_display_name(calendar)}
                  </span>
                  <.calendar_badge :if={calendar.primary}>
                    {dgettext("dashboard_calendar_providers", "Primary")}
                  </.calendar_badge>
                  <.calendar_badge :if={role(calendar, kind, @booking) == :default}>
                    {dgettext("dashboard_calendar_providers", "Default for bookings")}
                  </.calendar_badge>
                  <.calendar_badge :if={role(calendar, kind, @booking) == :booking}>
                    {dgettext("dashboard_calendar_providers", "Booking calendar")}
                  </.calendar_badge>
                  <.calendar_badge :if={calendar.free_busy_only}>
                    {dgettext("dashboard_calendar_providers", "Busy times only")}
                  </.calendar_badge>
                  <.calendar_badge :if={calendar.read_only and not calendar.free_busy_only}>
                    {dgettext("dashboard_calendar_providers", "Read-only")}
                  </.calendar_badge>
                </div>

                <.calendar_controls
                  id={"#{@id}-calendar-#{index}"}
                  calendar={calendar}
                  kind={kind}
                  integration_id={@integration.id}
                  target={@target}
                  booking?={booking_calendar?(calendar, @booking.ids)}
                />
              </div>

              <.booking_line
                :if={role(calendar, kind, @booking)}
                id={"#{@id}-calendar-#{index}-booking"}
                role={role(calendar, kind, @booking)}
                blocks?={kind == :booking}
                meeting_types={Map.get(@booking.meeting_types, calendar.id, 0)}
              />

              <p
                :if={helper(kind, calendar, @whole_mailbox?)}
                class="text-token-xs text-tymeslot-500"
              >
                {helper(kind, calendar, @whole_mailbox?)}
              </p>

              <div :if={choosable?(@integration, calendar, kind, @booking)}>
                <.action_button
                  id={"#{@id}-calendar-#{index}-use-for-bookings"}
                  variant={:outline}
                  size={:sm}
                  phx-click={push("use_for_bookings", @integration.id, calendar.id, @target)}
                  aria-label={
                    dgettext("dashboard_calendar_providers", "Use %{calendar} for bookings",
                      calendar: name(calendar)
                    )
                  }
                >
                  {dgettext("dashboard_calendar_providers", "Use for bookings")}
                </.action_button>
              </div>
            </li>
          </ul>

          <div class="flex flex-wrap gap-2.5">
            <div :if={@total_count == 0} class="flex items-center gap-2 py-2 text-tymeslot-400">
              <.icon name="hero-information-circle" class="h-4 w-4" />
              <span class="text-token-xs font-medium italic">
                {dgettext(
                  "dashboard_calendar_providers",
                  "No calendars found. Try refreshing the integration."
                )}
              </span>
            </div>
          </div>
        </div>

        <:footer>
          <div class="flex justify-end">
            <.action_button
              variant={:secondary}
              phx-click={@on_cancel}
            >
              {dgettext("dashboard_calendar_providers", "Done")}
            </.action_button>
          </div>
        </:footer>
      </TymeslotWeb.Components.CoreComponents.Modal.modal>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :role, :atom, required: true, values: [:default, :booking]
  attr :blocks?, :boolean, required: true, doc: "whether the booking rule keeps it blocking"
  attr :meeting_types, :integer, required: true, doc: "how many meeting types book into it"

  defp booking_line(assigns) do
    ~H"""
    <p id={@id} class="text-token-xs text-tymeslot-500">
      <span :if={@role == :default}>
        {dgettext(
          "dashboard_calendar_providers",
          "Meeting types that name no calendar book into this one."
        )}
      </span>
      <span :if={@meeting_types > 0}>
        {dngettext(
          "dashboard_calendar_providers",
          "%{count} meeting type books into this calendar.",
          "%{count} meeting types book into this calendar.",
          @meeting_types
        )}
      </span>
      <span :if={@blocks?}>
        {dgettext("dashboard_calendar_providers", "It always blocks your availability.")}
      </span>
      <.link
        navigate={~p"/dashboard/meeting-settings"}
        class="font-semibold text-turquoise-700 hover:text-turquoise-800"
      >
        {dgettext("dashboard_calendar_providers", "Choose a calendar per meeting type")}
      </.link>
    </p>
    """
  end

  slot :inner_block, required: true

  defp calendar_badge(assigns) do
    ~H"""
    <span class="rounded-token-sm bg-tymeslot-100 px-1.5 py-0.5 text-token-2xs font-black uppercase tracking-tighter text-tymeslot-600">
      {render_slot(@inner_block)}
    </span>
    """
  end

  attr :id, :string, required: true
  attr :calendar, :map, required: true
  attr :kind, :atom, required: true
  attr :integration_id, :integer, required: true
  attr :target, :any, required: true
  attr :booking?, :boolean, default: false, doc: "whether bookings go to this calendar"

  defp calendar_controls(%{kind: :exchange_main} = assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2">
      <.segmented_control
        id={"#{@id}-shown"}
        size={:sm}
        value={to_string(@calendar.selected)}
        aria_label={
          dgettext("dashboard_calendar_providers", "Show %{calendar} on your calendar",
            calendar: name(@calendar)
          )
        }
        on_change={push("set_calendar_shown", @integration_id, @calendar.id, @target)}
        param="shown"
      >
        <:option value="false" label={dgettext("dashboard_calendar_providers", "Off")} />
        <:option value="true" label={dgettext("dashboard_calendar_providers", "On")} />
      </.segmented_control>
      <.segmented_control
        id={"#{@id}-busy"}
        size={:sm}
        value={to_string(@calendar.blocks_availability)}
        aria_label={
          dgettext("dashboard_calendar_providers", "Busy times of %{calendar}",
            calendar: name(@calendar)
          )
        }
        on_change={push("set_calendar_blocking", @integration_id, @calendar.id, @target)}
        param="blocks"
      >
        <:option value="true" label={dgettext("dashboard_calendar_providers", "Block")} />
        <:option
          value="false"
          label={dgettext("dashboard_calendar_providers", "Don't block")}
          disabled={@booking?}
        />
      </.segmented_control>
    </div>
    """
  end

  defp calendar_controls(assigns) do
    ~H"""
    <.segmented_control
      id={"#{@id}-state"}
      size={:sm}
      value={Blocking.state(@calendar)}
      aria_label={
        dgettext("dashboard_calendar_providers", "Use of %{calendar}", calendar: name(@calendar))
      }
      on_change={push("set_calendar_state", @integration_id, @calendar.id, @target)}
      param="use"
    >
      <:option
        value="off"
        label={dgettext("dashboard_calendar_providers", "Off")}
        disabled={@kind == :booking}
      />
      <:option
        :if={@kind != :free_busy_only}
        value="show"
        label={dgettext("dashboard_calendar_providers", "Show only")}
        disabled={@kind == :booking}
      />
      <:option
        :if={@kind != :exchange_folder}
        value="block"
        label={
          if @kind == :free_busy_only,
            do: dgettext("dashboard_calendar_providers", "Block"),
            else: dgettext("dashboard_calendar_providers", "Show and block")
        }
      />
    </.segmented_control>
    """
  end

  defp push(event, integration_id, calendar_id, target),
    do:
      JS.push(event,
        value: %{integration_id: integration_id, calendar_id: calendar_id},
        target: target
      )

  defp name(calendar), do: DisplayHelpers.extract_calendar_display_name(calendar)

  # What bookings make of a calendar: the default one, which takes the
  # bookings of meeting types naming no calendar, another one bookings go
  # to, or neither. A mailbox folder of an Exchange login other than its
  # main calendar is only the default if it was stored as one; a meeting
  # type naming it does not make it a booking calendar (`Calendar.Blocking`).
  defp role(calendar, kind, booking) do
    cond do
      booking.default_id && UriUtils.uri_safe_match?(booking.default_id, calendar.id) -> :default
      kind != :exchange_folder and booking_calendar?(calendar, booking.ids) -> :booking
      true -> nil
    end
  end

  # Only the integration that takes the bookings of meeting types naming no
  # calendar offers to change where they go; on any other the choice would
  # move no booking.
  defp choosable?(integration, calendar, kind, booking) do
    booking.fallback? and role(calendar, kind, booking) != :default and
      Blocking.takes_bookings?(integration, calendar)
  end

  # The same id matcher the context refuses by, so the options disabled here
  # are exactly the ones it would refuse.
  defp booking_calendar?(calendar, booking_calendar_ids),
    do: Enum.any?(booking_calendar_ids, &UriUtils.uri_safe_match?(&1, calendar.id))

  # Another person's calendar is held to the booking rule as the main one is,
  # so one bookings go to shows as a booking calendar.
  defp kind(calendar, exchange?, booking_calendar_ids) do
    cond do
      exchange? and calendar.primary ->
        :exchange_main

      exchange? and not CalendarEntry.own?(calendar) ->
        delegated_kind(calendar, booking_calendar_ids)

      exchange? ->
        :exchange_folder

      booking_calendar?(calendar, booking_calendar_ids) ->
        :booking

      calendar.free_busy_only ->
        :free_busy_only

      true ->
        :other
    end
  end

  defp delegated_kind(calendar, booking_calendar_ids) do
    if booking_calendar?(calendar, booking_calendar_ids),
      do: :booking,
      else: :exchange_delegated
  end

  defp delegated_blocking?(integration, calendar),
    do: not CalendarEntry.own?(calendar) and Blocking.blocks?(integration, calendar)

  defp helper(:booking, _calendar, _whole_mailbox?), do: nil

  defp helper(:free_busy_only, _calendar, _whole_mailbox?),
    do:
      dgettext(
        "dashboard_calendar_providers",
        "Shared with you as busy times only. Tymeslot can block these times but cannot show the events."
      )

  defp helper(:exchange_main, _calendar, _whole_mailbox?),
    do:
      dgettext(
        "dashboard_calendar_providers",
        "Exchange reports busy times for your whole mailbox from your main calendar, so this choice works whether or not the calendar is shown."
      )

  defp helper(:exchange_delegated, calendar, _whole_mailbox?),
    do:
      dgettext(
        "dashboard_calendar_providers",
        "Exchange reports busy times for %{owner}'s whole mailbox from this calendar.",
        owner: CalendarEntry.owner_label(calendar)
      )

  defp helper(:exchange_folder, _calendar, true),
    do:
      dgettext(
        "dashboard_calendar_providers",
        "This folder's events are shown only; busy times come from your whole mailbox."
      )

  defp helper(:exchange_folder, _calendar, false),
    do:
      dgettext(
        "dashboard_calendar_providers",
        "Exchange reports busy times for your main calendar only."
      )

  defp helper(:other, _calendar, _whole_mailbox?), do: nil
end
