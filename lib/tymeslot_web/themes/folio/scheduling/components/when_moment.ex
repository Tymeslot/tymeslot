defmodule TymeslotWeb.Themes.Folio.Scheduling.Components.WhenMoment do
  @moduledoc """
  The time, which opens below the ways to work once a meeting type is
  chosen: a heading, how far ahead it can be booked (the length is in the
  chosen entry and the summary bar, so it is not said a third time) and,
  for a group type, how many people it takes (`GroupSession.hint`), the
  spot a seat move is moving, the timezone picker, Folio's month calendar
  (each day a button for the date fact) and the chosen day's times (the
  shared `SlotList`, a button per time for the time fact, with a group
  type's seats). Picking a time opens the details below by itself; there is
  no Next.

  A fixed-date type lists its planned sessions under the timezone picker
  (the shared `SessionList`); choosing one picks its day, as a day in the
  calendar does, and the calendar follows it to its month. With no session
  left to choose, the calendar and the times are not drawn and the list
  says why.

  The month buttons are labelled with the month they open, so they need no
  string of their own; they carry `calendar-nav-button` and the period
  intents (`data-intent="earlier"`, `"later"`), and the days `calendar-day`,
  as the visual harness and the suites look for them.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Timezones
  alias TymeslotWeb.Live.Scheduling.CalendarDays
  alias TymeslotWeb.Live.Scheduling.CalendarHelpers
  alias TymeslotWeb.Live.Scheduling.CalendarNavigation
  alias TymeslotWeb.Themes.Shared.Components.GroupSession
  alias TymeslotWeb.Themes.Shared.Components.SessionList
  alias TymeslotWeb.Themes.Shared.Components.SlotList
  alias TymeslotWeb.Themes.Shared.Components.TimezonePicker
  alias TymeslotWeb.Themes.Shared.Journey.Components, as: JourneyComponents
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers
  alias TymeslotWeb.Themes.Shared.PackageBooking
  alias TymeslotWeb.Themes.Shared.PackageParts
  alias TymeslotWeb.Themes.Shared.StepEvents

  import TymeslotWeb.Components.FlagHelpers, only: [timezone_flag: 1]
  import TymeslotWeb.Themes.Shared.Components.RetryAvailability, only: [retry_availability: 1]

  @impl Phoenix.LiveComponent
  defdelegate update(assigns, socket), to: StepEvents

  @impl Phoenix.LiveComponent
  defdelegate handle_event(event, params, socket), to: StepEvents

  @impl Phoenix.LiveComponent
  def render(assigns) do
    days =
      CalendarDays.get_calendar_days(
        assigns.user_timezone,
        assigns.current_year,
        assigns.current_month,
        assigns.week_start,
        assigns.organizer_profile,
        assigns.month_availability_map,
        assigns.meeting_type,
        assigns.booking_window_days
      )

    assigns =
      assign(assigns,
        days: days,
        package: PackageBooking.package?(assigns),
        month_notice: month_notice(days, assigns),
        prev_month_label: month_label(assigns.current_year, assigns.current_month, -1),
        next_month_label: month_label(assigns.current_year, assigns.current_month, 1)
      )

    ~H"""
    <section
      id={"#{@moment}-step"}
      class="folio-section folio-when booker-card"
      data-moment={@moment}
      data-moment-state={@moment_state}
    >
      <header class="folio-section__header">
        <JourneyComponents.moment_heading
          moment={@moment}
          moment_state={@moment_state}
          focus={assigns[:journey_focus]}
          class="folio-section__title"
        >
          {if @package,
            do: PackageParts.heading(),
            else: dpgettext("booking_voice", "folio", "When suits you?")}
        </JourneyComponents.moment_heading>
        <p :if={@booking_window_days && not @package} class="folio-muted">
          {dgettext("booking", "Bookings available up to %{advance}",
            advance: LocalizationHelpers.format_advance_booking_days(@booking_window_days)
          )}
        </p>
        <GroupSession.hint meeting_type={@meeting_type} />
      </header>

      <GroupSession.seat_move_notice
        from={assigns[:reschedule_seat_from]}
        timezone={@user_timezone}
      />

      <div class="folio-timezone">
        <%!-- Visual label only: the trigger carries its own accessible name. --%>
        <span class="folio-eyebrow" aria-hidden="true">{dgettext("booking", "Your timezone")}</span>
        <TimezonePicker.timezone_picker
          open={@timezone_dropdown_open}
          search={@timezone_search}
          target={@myself}
        >
          <:trigger>
            <span class="folio-timezone__current">
              <.timezone_flag
                timezone={@user_timezone}
                class="folio-timezone__flag"
                fallback_icon="🌐"
              />
              <span class="folio-timezone__name">{Timezones.time_label(@user_timezone)}</span>
            </span>
            <.icon name="hero-chevron-down-mini" class="folio-timezone__chevron" />
          </:trigger>
        </TimezonePicker.timezone_picker>
      </div>

      <SessionList.session_list
        sessions={assigns[:planned_sessions]}
        meeting_type={@meeting_type}
        currency={assigns[:host_currency]}
        locale={assigns[:locale]}
        selected_date={@selected_date}
        timezone={@user_timezone}
        target={@myself}
      />

      <div :if={SessionList.show_calendar?(assigns[:planned_sessions])} class="folio-calendar">
        <div class="folio-calendar__header">
          <button
            type="button"
            class="folio-calendar__nav calendar-nav-button"
            phx-click="prev_month"
            data-intent="earlier"
            phx-target={@myself}
            aria-label={@prev_month_label}
            disabled={
              CalendarNavigation.prev_month_disabled?(
                @current_year,
                @current_month,
                @user_timezone
              )
            }
          >
            <.icon name="hero-chevron-left-mini" class="folio-calendar__nav-icon" />
          </button>
          <h3
            id="folio-calendar-month"
            class="folio-calendar__month calendar-month-label"
            tabindex="-1"
          >
            {LocalizationHelpers.get_month_year_display(@current_year, @current_month)}
          </h3>
          <button
            type="button"
            class="folio-calendar__nav calendar-nav-button"
            phx-click="next_month"
            data-intent="later"
            phx-target={@myself}
            aria-label={@next_month_label}
            disabled={
              CalendarNavigation.next_month_disabled?(
                @current_year,
                @current_month,
                @user_timezone,
                @booking_window_days
              )
            }
          >
            <.icon name="hero-chevron-right-mini" class="folio-calendar__nav-icon" />
          </button>
        </div>

        <p :if={@month_availability_error} class="folio-calendar__notice" role="status">
          {@month_availability_error}
          <.retry_availability target={@myself} message={@month_availability_error} />
        </p>

        <div
          :if={@month_notice}
          class="folio-calendar__notice folio-calendar__notice--empty"
          role="status"
          data-testid="folio-month-empty"
        >
          <%= case @month_notice do %>
            <% :elsewhere -> %>
              <p>{dpgettext("booking_voice", "folio", "I'm fully booked this month.")}</p>
              <%!-- The month re-renders and takes this button with it, so the focus
                   moves to the month heading, which stays. --%>
              <button
                type="button"
                class="folio-button folio-button--secondary"
                phx-click={next_free_day(@myself, @calendar_landing.selected_date)}
                data-testid="folio-next-free-day"
              >
                {dpgettext("booking_voice", "folio", "Show my next free day")}
              </button>
            <% :booked -> %>
              <p>{dpgettext("booking_voice", "folio", "I'm fully booked this month.")}</p>
            <% :none_free -> %>
              <p>{dpgettext("booking_voice", "folio", "I have no free times at the moment.")}</p>
          <% end %>
        </div>

        <div class="folio-calendar__weekdays" aria-hidden="true">
          <span
            :for={day <- LocalizationHelpers.weekday_headings(@week_start)}
            class="folio-calendar__weekday"
          >
            {day}
          </span>
        </div>

        <div class={[
          "folio-calendar__grid",
          @availability_status == :loading && "folio-calendar__grid--loading"
        ]}>
          <%= for day <- @days do %>
            <% bookable = day[:available] && !day[:past] && day[:current_month] %>
            <button
              type="button"
              class={[
                "calendar-day",
                bookable && "calendar-day--available",
                @selected_date == day[:date] && "calendar-day--selected",
                !day[:current_month] && "calendar-day--other-month",
                day[:today] && "calendar-day--today",
                Map.get(day, :loading, false) && "calendar-day--loading"
              ]}
              data-testid="calendar-day"
              data-date={day[:date]}
              data-fact={day[:current_month] && "date"}
              data-value={day[:current_month] && day[:date]}
              phx-click={select_date(@myself)}
              phx-value-date={day[:date]}
              phx-target={@myself}
              disabled={!bookable || Map.get(day, :loading, false)}
              aria-label={LocalizationHelpers.format_full_date_label(day[:date])}
              aria-current={day[:today] && "date"}
              aria-pressed={to_string(@selected_date == day[:date])}
            >
              <span class="calendar-day__number" aria-hidden="true">{day[:day]}</span>
            </button>
          <% end %>
        </div>
      </div>

      <SlotList.slot_list
        :if={SessionList.show_calendar?(assigns[:planned_sessions])}
        selected_date={@selected_date}
        selected_time={@selected_time}
        available_slots={@available_slots}
        loading_slots={@loading_slots}
        calendar_error={@calendar_error}
        slot_interval_minutes={@slot_interval_minutes}
        duration_minutes={@duration_minutes}
        expanded_hour={@expanded_hour}
        meeting_type={@meeting_type}
        target={@myself}
        heading_tag="h3"
        period_tag="h4"
        auto_scroll={false}
      />
    </section>
    """
  end

  # The name of the month `delta` months from the one on screen, which labels
  # the button that opens it.
  defp month_label(year, month, delta) when is_integer(year) and is_integer(month) do
    index = year * 12 + (month - 1) + delta
    LocalizationHelpers.get_month_year_display(div(index, 12), rem(index, 12) + 1)
  end

  defp month_label(_year, _month, _delta), do: nil

  # A day's click: its times, brought into view. The times stack under the
  # month at every width, and the slot list leaves the view alone
  # (`auto_scroll={false}`, so that the times loading as the moment opens do
  # not carry its heading away), so the click asks for the times heading at
  # the top itself. A tapped button is not focused on iOS Safari, so the
  # heading taking the focus would not move the page there.
  defp select_date(target) do
    "select_date"
    |> JS.push(target: target)
    |> JS.dispatch("tymeslot:reveal", to: "#slots-container .slot-list__heading")
  end

  # The button's click: back to the landing's month and week, then its day
  # selected (the return alone leaves no day selected, so no times show), then
  # the focus on the month heading.
  defp next_free_day(target, date) do
    "first_available_week"
    |> JS.push(target: target)
    |> JS.push("select_date", value: %{date: date}, target: target)
    |> JS.focus(to: "#folio-calendar-month")
  end

  # What a month with no free day says: nothing while it loads or while a
  # day of its own can be picked; `:elsewhere` when the page landed on a
  # free day in another month (the button goes there); `:none_free` at the
  # end of the booking window, where no later month can have a free day, once
  # the page has looked through the earlier ones; `:booked` otherwise, since
  # another month may have one the page did not land on. A later one may, after
  # a `?date=` link, a language switch or a first free day beyond the landing's
  # search; an earlier one, when the visitor had moved on, or come by such a
  # link, before the page looked there.
  defp month_notice(days, assigns) do
    cond do
      not month_empty?(days, assigns.availability_status) -> nil
      landed_elsewhere?(assigns) -> :elsewhere
      window_ends_here?(assigns) and not past_landing?(assigns) -> :none_free
      true -> :booked
    end
  end

  # Whether the month on show is later than the one the page left the calendar
  # on, which is as far as it has looked for a free day.
  defp past_landing?(%{calendar_landing: %{current_year: year, current_month: month}} = assigns),
    do: {year, month} < {assigns.current_year, assigns.current_month}

  defp past_landing?(_assigns), do: false

  defp window_ends_here?(assigns) do
    CalendarNavigation.next_month_disabled?(
      assigns.current_year,
      assigns.current_month,
      assigns.user_timezone,
      assigns.booking_window_days
    )
  end

  # Folio says so beside its slow-load line too, where the shared rule
  # (`CalendarDays.nothing_free?/2`) keeps quiet, since its month notice is a
  # neutral note that may offer a way on rather than a claim about the month.
  defp month_empty?(days, :error), do: CalendarDays.none_free?(days)
  defp month_empty?(days, status), do: CalendarDays.nothing_free?(days, status)

  # The page landed the visitor on a free day (`landing_week/1` is set only
  # then) in another month than the one on show; `calendar_landing` keeps
  # the landing's month.
  defp landed_elsewhere?(
         %{calendar_landing: %{current_year: year, current_month: month}} = assigns
       ),
       do:
         CalendarHelpers.landing_week(assigns) != nil and
           {year, month} != {assigns.current_year, assigns.current_month}

  defp landed_elsewhere?(_assigns), do: false
end
