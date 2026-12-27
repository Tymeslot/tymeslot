defmodule TymeslotWeb.Themes.Rhythm.Scheduling.Components.ScheduleComponent do
  @moduledoc """
  Rhythm theme component for the schedule (date/time selection) step.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Timezones
  alias TymeslotWeb.Live.Scheduling.CalendarDays
  alias TymeslotWeb.Live.Scheduling.CalendarNavigation
  alias TymeslotWeb.Themes.Rhythm.Shared.OrganizerHeader
  alias TymeslotWeb.Themes.Shared.BookingText
  alias TymeslotWeb.Themes.Shared.ChosenLength
  alias TymeslotWeb.Themes.Shared.Components.GroupSession
  alias TymeslotWeb.Themes.Shared.Components.MeetingTypeDescription
  alias TymeslotWeb.Themes.Shared.Components.SessionList
  alias TymeslotWeb.Themes.Shared.Components.SlotList
  alias TymeslotWeb.Themes.Shared.Components.TimezonePicker
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers
  alias TymeslotWeb.Themes.Shared.StepEvents

  import TymeslotWeb.Components.FlagHelpers, only: [timezone_flag: 1]
  import TymeslotWeb.Themes.Shared.Components.RetryAvailability, only: [retry_availability: 1]

  @impl Phoenix.LiveComponent
  defdelegate update(assigns, socket), to: StepEvents

  # Selection is decided by the shared scheduling LiveView, which owns
  # `selected_date` and `selected_time` and passes them back down: a day click
  # re-selects rather than clears, a time click toggles.
  @impl Phoenix.LiveComponent
  defdelegate handle_event(event, params, socket), to: StepEvents

  @impl Phoenix.LiveComponent
  def render(assigns) do
    week_days =
      CalendarDays.get_week_days(
        assigns.current_week_start,
        assigns.organizer_profile,
        assigns.month_availability_map,
        assigns.user_timezone,
        ChosenLength.meeting_type(assigns),
        assigns.booking_window_days
      )

    assigns =
      assign(assigns,
        week_days: week_days,
        week_empty: CalendarDays.nothing_free?(week_days, assigns.availability_status)
      )

    ~H"""
    <div
      class="scheduling-box booker-card"
      data-locale={@locale}
      data-testid="booker-card"
      id={assigns[:moment] && "#{assigns[:moment]}-step"}
      data-moment={assigns[:moment]}
      data-moment-state={assigns[:moment_state]}
    >
      <div class="slide-container">
        <div class="slide slide--enter active">
          <div class="slide-content schedule-slide">
            <GroupSession.seat_move_notice
              from={assigns[:reschedule_seat_from]}
              timezone={@user_timezone}
            />
            <div class="schedule-header">
              <OrganizerHeader.organizer_header_small
                organizer_profile={@organizer_profile}
                meeting_type={@meeting_type}
                length_label={
                  BookingText.duration_label(Map.put(assigns, :duration, @selected_duration))
                }
                host_currency={@host_currency}
                show_price={!@is_rescheduling}
                locale={@locale}
                moment={assigns[:moment]}
                moment_state={assigns[:moment_state]}
                focus={assigns[:journey_focus]}
              />
              <MeetingTypeDescription.description
                id="schedule-meeting-description"
                meeting_type={@meeting_type}
                class="schedule-header__description"
              />
              <div class="timezone-selector-container">
                <%!-- Visual label only: it names no control (the trigger below carries
                     its own accessible name), so it must not be a <label> element. --%>
                <div class="timezone-label">{dgettext("booking", "Your timezone")}:</div>
                <TimezonePicker.timezone_picker
                  open={@timezone_dropdown_open}
                  search={@timezone_search}
                  target={@myself}
                >
                  <:trigger>
                    <div class="timezone-display">
                      <.timezone_flag
                        timezone={@user_timezone}
                        class="timezone-flag"
                        fallback_icon="hero-globe-alt"
                      />
                      <span class="timezone-text">{Timezones.time_label(@user_timezone)}</span>
                    </div>
                    <.icon name="hero-chevron-down" class="timezone-arrow" />
                  </:trigger>
                </TimezonePicker.timezone_picker>
              </div>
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

            <div :if={SessionList.show_calendar?(assigns[:planned_sessions])} class="schedule-grid">
              <div class="calendar-section calendar-section-wrapper">
                <div class="calendar-header">
                  <button
                    class="calendar-nav-button phx-click-loading:animate-pulse phx-click-loading:pointer-events-none"
                    phx-click="prev_week"
                    aria-label={dgettext("booking", "Previous week")}
                    phx-target={@myself}
                    data-intent="earlier"
                    disabled={
                      CalendarNavigation.prev_week_disabled?(@current_week_start, @user_timezone)
                    }
                  >
                    <.icon name="hero-arrow-left" class="inline-icon stroke-2" />
                  </button>
                  <h3 class="calendar-month-year">
                    {LocalizationHelpers.get_week_display(@current_week_start)}
                  </h3>
                  <div class="cluster cluster-xs">
                    <button
                      class="calendar-nav-button phx-click-loading:animate-pulse phx-click-loading:pointer-events-none"
                      phx-click="next_week"
                      aria-label={dgettext("booking", "Next week")}
                      phx-target={@myself}
                      data-intent="later"
                      disabled={
                        CalendarNavigation.next_week_disabled?(
                          @current_week_start,
                          @user_timezone,
                          @booking_window_days
                        )
                      }
                    >
                      <.icon name="hero-arrow-right" class="inline-icon stroke-2" />
                    </button>
                  </div>
                </div>

                <div :if={@month_availability_error} class="calendar-error-inline">
                  <.icon name="hero-exclamation-triangle" />
                  {@month_availability_error}
                  <.retry_availability target={@myself} message={@month_availability_error} />
                </div>

                <div class="calendar-grid">
                  <%= for day <- @week_days do %>
                    <button
                      class={[
                        "calendar-day",
                        @selected_date == day.date && "selected",
                        day.loading && "calendar-day--loading"
                      ]}
                      data-testid="calendar-day"
                      data-date={day.date}
                      data-fact="date"
                      data-value={day.date}
                      phx-click="select_date"
                      phx-value-date={day.date}
                      phx-target={@myself}
                      disabled={not day.available || day.loading}
                      aria-current={day.today && "date"}
                      aria-pressed={to_string(@selected_date == day.date)}
                    >
                      <%!-- The name starts with the visible text, so speech input
                            can say what is on screen; the full date follows for
                            screen readers. --%>
                      <div class="day-name">{day.day_name}</div>
                      <div class="day-number">{day.day_number}</div>
                      <span class="sr-only">
                        , {LocalizationHelpers.format_full_date_label(day.date)}
                      </span>
                    </button>
                  <% end %>
                </div>
              </div>

              <SlotList.slot_list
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
                nothing_free={if(@week_empty, do: :week)}
                heading_tag="h3"
                period_tag="h4"
              />
            </div>

            <div class="slide-actions horizontal" data-testid="schedule-actions">
              <button
                :if={@entered_via_overview or ChosenLength.choose?(assigns)}
                class="prev-button"
                phx-click="back_step"
                phx-target={@myself}
                data-testid="back-step"
                data-intent="back"
              >
                <.icon name="hero-arrow-left" class="inline-icon" />
                {dgettext("booking", "Back")}
              </button>
              <button
                class={
                  if @selected_date && @selected_time, do: "next-button", else: "next-button disabled"
                }
                phx-click="next_step"
                phx-target={@myself}
                data-testid="next-step"
                data-intent="continue"
                disabled={is_nil(@selected_date) or is_nil(@selected_time)}
              >
                {dgettext("booking", "Next")}
                <.icon name="hero-arrow-right" class="inline-icon" />
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end
end
