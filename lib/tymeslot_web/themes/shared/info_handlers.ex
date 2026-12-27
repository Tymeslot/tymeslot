defmodule TymeslotWeb.Themes.Shared.InfoHandlers do
  @moduledoc """
  Shared handle_info handlers for theme scheduling LiveViews.
  """
  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3]
  require Logger

  alias Phoenix.LiveView.Socket
  alias Tymeslot.BookingSeries
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.SeatView
  alias Tymeslot.MeetingTypes.BookerChanges
  alias TymeslotWeb.Components.MeetingUtils
  alias TymeslotWeb.Live.Scheduling.AvailabilityHelpers
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingErrorMessage
  alias TymeslotWeb.Live.Scheduling.Handlers.SlotFetchingHandlerComponent
  alias TymeslotWeb.Live.Scheduling.NextAvailable
  alias TymeslotWeb.Live.Scheduling.SlotReads
  alias TymeslotWeb.Live.Scheduling.WeekSlots
  alias TymeslotWeb.Themes.Shared.BookingFlow
  alias TymeslotWeb.Themes.Shared.BookingLocation
  alias TymeslotWeb.Themes.Shared.BookingSuccess
  alias TymeslotWeb.Themes.Shared.ChosenLength
  alias TymeslotWeb.Themes.Shared.GuestBooking
  alias TymeslotWeb.Themes.Shared.Journey
  alias TymeslotWeb.Themes.Shared.Journey.Navigators.Reveal
  alias TymeslotWeb.Themes.Shared.Journey.Progress
  alias TymeslotWeb.Themes.Shared.Journey.Runtime
  alias TymeslotWeb.Themes.Shared.LiveHelpers.Mount
  alias TymeslotWeb.Themes.Shared.PackageBooking
  alias TymeslotWeb.Themes.Shared.PaymentReturnComponents
  alias TymeslotWeb.Themes.Shared.VerificationResend

  @doc """
  Routes a message the scheduling LiveView received to its handler.

  Returns `:unhandled` for a message the booking flow does not own, so the
  LiveView can offer it to the theme and otherwise ignore it.
  """
  @spec route(term(), Socket.t()) :: {:noreply, Socket.t()} | :unhandled
  def route({:flash, {type, message}}, socket), do: {:noreply, put_flash(socket, type, message)}

  def route({:calendar_events_updated, _user_id, _changed_uids}, socket),
    do: handle_calendar_events_updated(socket)

  def route({:calendar_sync_complete, _user_id, _integration_id}, socket),
    do: handle_calendar_events_updated(socket)

  def route(:refresh_availability, socket), do: handle_refresh_availability(socket)

  # The organiser's dashboard calendar hears these on the same topic; a
  # booking page has nothing to redraw for either.
  def route({:calendar_sync_failed, _user_id, _integration_id}, socket), do: {:noreply, socket}

  def route({:calendar_delete_result, _user_id, _token, _outcome}, socket),
    do: {:noreply, socket}

  def route({:calendar_delete_scheduled, _user_id, _token, _address, _scope}, socket),
    do: {:noreply, socket}

  def route({:calendar_delete_cancelled, _user_id, _token}, socket), do: {:noreply, socket}

  def route(:close_dropdown, socket), do: handle_close_dropdown(socket)

  def route({:verification_resend_ready, token}, socket),
    do: VerificationResend.ready(socket, token)

  def route({:fetch_available_slots, date, duration, timezone}, socket),
    do: handle_fetch_available_slots(socket, date, duration, timezone)

  def route({:load_slots, date}, socket), do: handle_load_slots(socket, date)

  def route({:seat_update, meeting_type_id}, socket),
    do: handle_seat_update(socket, meeting_type_id)

  def route({ref, {:ok, availability_map}}, socket) when is_reference(ref),
    do: handle_availability_ok(socket, ref, availability_map)

  def route({ref, {:error, reason}}, socket) when is_reference(ref),
    do: handle_availability_error(socket, ref, reason)

  # A monitor this LiveView never asked for — LiveView's own channel
  # intercepts the ones it owns before delegating here. The availability
  # fetch cannot produce one (its task is linked, so a crash kills this
  # process instead), so there is nothing to finalise: ignore it rather
  # than let it reach `handle_unexpected/2` and log a warning per stray
  # monitor on a public page.
  def route({:DOWN, _ref, :process, _pid, _reason}, socket), do: {:noreply, socket}

  # PubSub broadcasts for embedded paid bookings — see
  # `BookingSubmissionHandlerComponent.handle_payment_required_embedded/3`.
  def route(:paid, socket), do: handle_payment_paid(socket)

  # A held group seat's outcome, on the hold's own topic
  # (`BookingSubmissionHandlerComponent.handle_seat_payment_required/5`).
  def route({:paid, participant_id}, socket) when is_binary(participant_id),
    do: handle_seat_payment_paid(socket, participant_id)

  def route(:expired, socket), do: handle_payment_expired(socket)
  def route(_message, _socket), do: :unhandled

  # One sync broadcasts several messages (a cache update per batch of events,
  # then its completion), and a day's read can hold the page for as long as a
  # slow calendar is waited for. So the first message only starts this wait,
  # and the refresh at its end reads once for all that arrived meanwhile.
  @calendar_refresh_delay_ms Application.compile_env(
                               :tymeslot,
                               :calendar_refresh_delay_ms,
                               1_000
                             )

  @doc """
  Handles the host's calendar having changed or finished a sync, via PubSub.

  Schedules one refresh (`handle_refresh_availability/1`) and lets any message
  arriving before it runs share it. A message arriving once it has started
  schedules the next, so the last change is always read.
  """
  @spec handle_calendar_events_updated(Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_calendar_events_updated(socket) do
    if socket.assigns[:calendar_refresh_timer_ref] do
      {:noreply, socket}
    else
      ref = Process.send_after(self(), :refresh_availability, @calendar_refresh_delay_ms)
      {:noreply, assign(socket, :calendar_refresh_timer_ref, ref)}
    end
  end

  @doc """
  Refreshes what the page offers after the host's calendar changed, for the
  moment and the day the visitor is on when it runs.

  Re-fetches the month availability map and, while the visitor has not moved
  past the moment collecting the slot (`Progress.at_or_before?/2`), a week
  view's week and the chosen day's times. The times are replaced in place, and
  the chosen time is dropped only when it is no longer among them, with the
  notice of a lost slot where the details open beside the picker and close with
  the time; a failed read changes neither. Once the visitor has moved past that
  moment, the booking they are completing keeps its time, unless the host gave a
  date they picked another length (`ChosenLength.changed?/2`): then they choose
  again, as after a seat update. A package's dates are read again as a whole
  instead (`BookingFlow.refresh_package/1`).
  """
  @spec handle_refresh_availability(Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_refresh_availability(socket) do
    refresh =
      if PackageBooking.package?(socket.assigns),
        do: &BookingFlow.refresh_package/1,
        else: &refresh_availability/1

    {:noreply,
     socket
     |> assign(:calendar_refresh_timer_ref, nil)
     |> SlotReads.uncharged(refresh)}
  end

  # The day comes last: the month and the week are read in tasks of their own,
  # which run while it holds the page.
  defp refresh_availability(%{assigns: before} = socket) do
    socket = AvailabilityHelpers.fetch_month_availability_async(socket)

    refreshed =
      if Progress.at_or_before?(socket.assigns, :slot),
        do: socket |> WeekSlots.refetch() |> refresh_chosen_day(),
        else: socket

    if refreshed.assigns[:selected_time] && slot_moment_reached?(refreshed.assigns) &&
         ChosenLength.changed?(before, refreshed.assigns),
       do: choose_again(refreshed, :session_length_changed),
       else: refreshed
  end

  defp refresh_chosen_day(%{assigns: %{selected_date: date}} = socket)
       when is_binary(date) and date != "" do
    with true <- is_map(socket.assigns[:organizer_profile]),
         {:ok, socket} <- reread_day(socket, date) do
      if slot_still_available?(socket.assigns[:available_slots], socket.assigns[:selected_time]),
        do: socket,
        else: socket |> flash_closed_details() |> assign(:selected_time, nil)
    else
      _no_organiser_or_failed_read -> socket
    end
  end

  defp refresh_chosen_day(socket), do: socket

  # Where one moment collects the time and the details, the visitor may be
  # typing below the picker when the time goes. Elsewhere they are still
  # looking at the times, which show that it went.
  defp flash_closed_details(%{assigns: %{selected_time: time} = assigns} = socket)
       when is_binary(time) do
    if Progress.collecting_now?(assigns, :attendee),
      do: flash_refusal(socket, :slot_taken),
      else: socket
  end

  defp flash_closed_details(socket), do: socket

  # The day's times read again in place, for a refresh the visitor did not ask
  # for. Its failure is not something they caused and must not cost them what
  # they already have, so it answers `:error` rather than the socket the
  # shared fetch wiped the list of and gave an alarming banner.
  defp reread_day(socket, date) do
    duration = socket.assigns[:duration] || socket.assigns[:selected_duration]
    timezone = socket.assigns[:user_timezone]

    case SlotFetchingHandlerComponent.fetch_available_slots(socket, date, duration, timezone) do
      {:ok, socket} -> {:ok, socket}
      {:error, _failed_socket} -> :error
    end
  end

  @doc """
  Handles month availability fetch completion (success).
  """
  @spec handle_availability_ok(Phoenix.LiveView.Socket.t(), reference(), map()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_availability_ok(socket, ref, availability_map) do
    Process.demonitor(ref, [:flush])
    finalize_availability_task(socket, ref, :loaded, availability_map, & &1)
  end

  @doc """
  Handles month availability fetch completion (error).

  The page keeps what to tell the visitor in `:month_availability_error`,
  worded as a failed day is, so a calendar only its host can reconnect is not
  passed off as a slow one.

  There is no crash counterpart: the fetch runs in a *linked* task, so a
  task that raises takes the LiveView with it and never delivers a
  `:DOWN` anyone could act on. A handler for one would be unreachable
  code pretending the page degrades gracefully.
  """
  @spec handle_availability_error(Phoenix.LiveView.Socket.t(), reference(), any()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_availability_error(socket, ref, reason) do
    Process.demonitor(ref, [:flush])

    # A visitor past the read limit (`SlotReads`) is no fault to log, and a
    # script would write a line per click.
    finalize_availability_task(socket, ref, :error, nil, fn socket ->
      if reason != :rate_limited,
        do: Logger.warning("Month availability fetch failed", reason: LogFormat.reason(reason))

      assign(
        socket,
        :month_availability_error,
        SlotFetchingHandlerComponent.slot_fetch_error_message(socket, reason)
      )
    end)
  end

  # Applies the terminal availability-task state, but only for the *current*
  # task ref — a stale ref (the user moved on before the fetch finished) is a
  # no-op. `on_active` is given the socket only when the ref matches, so a
  # superseded fetch neither logs a warning nor leaves an error on the page.
  defp finalize_availability_task(socket, ref, status, map, on_active) do
    if ref == socket.assigns[:availability_task_ref] do
      socket =
        socket
        |> assign(:month_availability_error, nil)
        |> on_active.()
        |> assign(:month_availability_map, map)
        |> assign(:availability_status, status)
        |> assign(:availability_task, nil)
        |> assign(:availability_task_ref, nil)
        |> apply_auto_selection(status)
        # The landing can move the week under a grid that has already loaded.
        |> WeekSlots.follow_week()

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # Landing the booker on the first bookable day. This runs on the task result
  # rather than on schedule-step entry because the availability map does not
  # exist yet at entry — it is precisely this message that carries it.
  #
  # A `:refetch` means the whole loaded range was dead, so the window has moved
  # forward and needs its own fetch; the hop counter inside NextAvailable stops
  # that walking forever.
  #
  # Only a loaded map is searched. On an :error the map is nil, which
  # is indistinguishable from "no day is free" — advancing the month on a
  # failed fetch would march the booker through months nobody has successfully
  # looked at.
  #
  # A landing on a day the loaded map does hold can still change month: the
  # map spans the six-week grid, so its trailing row reaches into next month.
  # Without a fetch for the month landed on, only those trailing days would be
  # clickable. The landing is settled by then, so the second fetch does not
  # land again.
  defp apply_auto_selection(socket, :loaded) do
    shown_month = {socket.assigns[:current_year], socket.assigns[:current_month]}

    case NextAvailable.apply(socket) do
      {socket, :refetch} ->
        AvailabilityHelpers.fetch_month_availability_async(socket)

      {socket, :done} ->
        if {socket.assigns[:current_year], socket.assigns[:current_month]} == shown_month,
          do: socket,
          else: AvailabilityHelpers.fetch_month_availability_async(socket)
    end
  end

  # A failed fetch still spends the attempt. The booker is on the schedule step
  # looking at the error banner; leaving the landing armed means the next fetch
  # to succeed — a month arrow, a week arrow, a calendar-sync broadcast — picks
  # a day and re-aligns the window onto it, moving the calendar backwards under
  # a booker who asked to go forwards.
  defp apply_auto_selection(socket, _failed), do: NextAvailable.settle(socket)

  @doc """
  Handles common dropdown closing logic.
  """
  @spec handle_close_dropdown(Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_close_dropdown(socket) do
    {:noreply, assign(socket, :timezone_dropdown_open, false)}
  end

  @doc """
  Handles fetching available slots.
  """
  @spec handle_fetch_available_slots(
          Phoenix.LiveView.Socket.t(),
          String.t(),
          String.t() | integer(),
          String.t()
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_fetch_available_slots(socket, date, duration, timezone) do
    {_result, updated_socket} =
      SlotFetchingHandlerComponent.fetch_available_slots(socket, date, duration, timezone)

    {:noreply, check_carried_time(updated_socket, date)}
  end

  # A time the URL carried (a deep link, or a language switch, which
  # redirects with the day and time chosen) is checked once, against the
  # first times fetched for its day. On a page that opens its moments by
  # itself the time alone made the slot known, so the page moved on past
  # the calendar; a time no longer free, or one whose day's times failed to
  # load (a failed fetch offers none, so it cannot be confirmed free), is
  # dropped there, with what was built on it, and the page settles back on
  # the moment collecting the slot. A paged journey keeps it: its booking
  # step is already on screen, and the submission refuses a time that was
  # taken.
  defp check_carried_time(%{assigns: %{carried_time: time, selected_date: date}} = socket, date)
       when is_binary(time) do
    socket = assign(socket, :carried_time, nil)

    if Reveal.journey?(socket.assigns[:journey]) and socket.assigns[:selected_time] == time and
         not slot_still_available?(socket.assigns[:available_slots], time) do
      before = socket.assigns[:current_state]
      socket = socket |> Runtime.clear([:slot]) |> Runtime.settle()

      if socket.assigns[:current_state] == before,
        do: socket,
        else: assign(socket, :journey_focus, socket.assigns[:current_state])
    else
      socket
    end
  end

  defp check_carried_time(socket, _date), do: socket

  @doc """
  Handles loading slots for a specific date.
  """
  @spec handle_load_slots(Phoenix.LiveView.Socket.t(), String.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_load_slots(socket, date) do
    case SlotFetchingHandlerComponent.load_slots(socket, date) do
      {:ok, updated_socket} -> {:noreply, updated_socket}
    end
  end

  # A burst of seat changes on a popular slot broadcasts one message per
  # change; without coalescing, every one of them drove its own synchronous,
  # uncached refetch on every connected page. Trailing-edge debounce: the
  # first update in a quiet period refreshes immediately, and any further
  # ones within the window collapse into a single re-check once it elapses,
  # rather than one full refetch per broadcast per page.
  @seat_update_debounce_ms Application.compile_env(:tymeslot, :seat_update_debounce_ms, 500)

  @doc """
  Handles a `{:seat_update, meeting_type_id}` broadcast from the domain layer.

  Refetches slots for the currently displayed date (and a week view's week)
  and updates them in place, never clearing the visitor's selection, unless
  the selected slot has filled up, in which case the visitor goes back to the
  moment collecting the slot with the same flash and recovery as a lost
  submit race. A package's dates are read again as a whole
  (`BookingFlow.refresh_package/1`).

  Only while the booker is on the moment collecting the slot or a later one:
  on an outcome the "missing" slot is very likely the one this booker just
  took, and before the slot's moment nothing has been chosen.
  """
  @spec handle_seat_update(Phoenix.LiveView.Socket.t(), term()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_seat_update(socket, meeting_type_id) do
    with %{id: ^meeting_type_id} <- socket.assigns[:meeting_type],
         true <- slot_moment_reached?(socket.assigns),
         refresh when is_function(refresh) <- seat_refresh(socket.assigns) do
      debounce_or_refresh_seats(socket, meeting_type_id, refresh)
    else
      _other -> {:noreply, socket}
    end
  end

  # A package shows the seats of all its dates, whichever is selected; any
  # other type those of the day on screen.
  defp seat_refresh(assigns) do
    date = assigns[:selected_date]

    cond do
      PackageBooking.package?(assigns) -> &BookingFlow.refresh_package/1
      is_binary(date) -> &refresh_seats_for_date(&1, date)
      true -> nil
    end
  end

  defp slot_moment_reached?(%{journey: %{moments: _moments} = journey} = assigns) do
    Progress.collecting_now?(assigns, :slot) or
      (Journey.moment(journey, assigns[:current_state]) != nil and
         not Progress.at_or_before?(assigns, :slot))
  end

  defp slot_moment_reached?(_assigns), do: false

  defp debounce_or_refresh_seats(socket, meeting_type_id, refresh) do
    now = System.monotonic_time(:millisecond)
    last_refreshed_at = socket.assigns[:seat_update_refreshed_at]

    if is_integer(last_refreshed_at) and now - last_refreshed_at < @seat_update_debounce_ms do
      schedule_trailing_seat_update(socket, meeting_type_id)
    else
      socket =
        socket
        |> assign(:seat_update_refreshed_at, now)
        |> assign(:seat_update_timer_ref, nil)

      {:noreply, SlotReads.uncharged(socket, refresh)}
    end
  end

  # At most one trailing refresh is ever pending: a timer already scheduled
  # means a later broadcast in the same quiet-period window is redundant with
  # it, so it is dropped rather than stacking another one behind it.
  defp schedule_trailing_seat_update(socket, meeting_type_id) do
    if socket.assigns[:seat_update_timer_ref] do
      {:noreply, socket}
    else
      ref = Process.send_after(self(), {:seat_update, meeting_type_id}, @seat_update_debounce_ms)
      {:noreply, assign(socket, :seat_update_timer_ref, ref)}
    end
  end

  defp refresh_seats_for_date(socket, date) do
    case reread_day(socket, date) do
      {:ok, updated_socket} ->
        updated_socket
        |> WeekSlots.refetch()
        |> AvailabilityHelpers.assign_planned_sessions()
        |> apply_refreshed_seats(socket.assigns)

      # The booker's selection stands until a successful refresh (or the
      # submit-time check) says otherwise.
      :error ->
        socket
    end
  end

  # `before` is the page before the refresh: a booker shown one length must not
  # be left to book another.
  defp apply_refreshed_seats(socket, before) do
    selected_time = socket.assigns[:selected_time]

    cond do
      is_nil(selected_time) ->
        socket

      not slot_still_available?(socket.assigns[:available_slots], selected_time) ->
        choose_again(socket, :slot_taken)

      ChosenLength.changed?(before, socket.assigns) ->
        choose_again(socket, :session_length_changed)

      true ->
        GuestBooking.assign_seat_cap(socket)
    end
  end

  defp choose_again(socket, reason) do
    socket
    |> flash_refusal(reason)
    |> BookingFlow.return_to_schedule_for_new_slot(&Runtime.transition_to/3)
  end

  defp flash_refusal(socket, reason),
    do:
      put_flash(
        socket,
        :error,
        BookingErrorMessage.voiced(reason, socket.assigns[:theme_id])
      )

  defp slot_still_available?(slots, time) do
    slots
    |> MeetingUtils.normalize_slot_list()
    |> Enum.any?(&(&1.time == time))
  end

  @doc """
  Handles the `:paid` PubSub broadcast for an embedded paid booking.

  The booker iframe subscribed to `meeting_payment:<meeting_id>` when it
  pushed Stripe Checkout to a new tab; when the webhook confirms the
  payment we flip the iframe directly to the theme's `:confirmation`
  view so the attendee never sees Stripe inside the host's page, and tell
  the embedding page about the booking (`BookingSuccess`). A group seat's
  payment has a message of its own (`handle_seat_payment_paid/2`), so the
  meeting's attendee is the booker here.
  """
  @spec handle_payment_paid(Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_payment_paid(socket) do
    case socket.assigns do
      # A seat's wait ends on its hold's `{:paid, participant_id}`: a bare
      # `:paid` names no seat, and the group meeting has no attendee.
      %{awaiting_payment_hold: %{}} ->
        {:noreply, socket}

      %{current_state: :awaiting_payment, awaiting_payment_meeting: %{} = meeting} ->
        socket =
          socket
          |> assign(:meeting_uid, meeting.uid)
          |> assign(:seat_token, nil)
          |> assign(:booker_may_change, BookerChanges.allowed?(meeting))
          |> BookingLocation.assign_booked(meeting)
          |> assign(:name, meeting.attendee_name)
          |> assign(:email, meeting.attendee_email)
          |> assign(:paid_payment, paid_payment(meeting))
          |> Runtime.forget_payment_wait()
          |> BookingSuccess.prepare(meeting, %{
            name: meeting.attendee_name,
            email: meeting.attendee_email
          })

        {:noreply,
         socket |> Runtime.transition_to(:confirmation, %{}) |> BookingSuccess.dispatch()}

      # Only the wait ends on a payment: a broadcast repeated once the page
      # has moved on (the confirmation, a booking started again) moves
      # nothing.
      _not_waiting ->
        {:noreply, socket}
    end
  end

  # What the payment took, for the confirmation to say the booking is paid,
  # in the locale the confirmation is shown in (`MeetingPrice.paid_price/2`).
  defp paid_payment(meeting),
    do: BookingPayments.payment_for_meeting(meeting.id, meeting.organizer_user_id)

  @doc """
  Handles a held group seat's `{:paid, participant_id}` broadcast, on the
  hold's topic the embedded booker subscribed to when Stripe Checkout
  opened in a new tab.

  The payment made the hold a participant, so the confirmation is that
  seat's, as for a free seat: its own calendar file (never the shared
  meeting's uid), the location it was booked at, and the name and email
  the booker gave, from the hold. The seat is looked up by its participant,
  since a late payment can seat the booker on a meeting other than the
  hold's (`SeatView.for_participant/1`). A seat that cannot be read (the
  participant gone by the time the page asks) is logged, and the booker
  still reaches the confirmation, without the seat's calendar file and at
  the held meeting's location, rather than waiting on a payment that has
  already gone through; the embedding page is then told nothing, as only
  the seat names the booking (`BookingSuccess`). Only the wait for a seat
  moves: a broadcast once the page has moved on changes nothing.
  """
  @spec handle_seat_payment_paid(Socket.t(), binary()) :: {:noreply, Socket.t()}
  def handle_seat_payment_paid(socket, participant_id) do
    case socket.assigns do
      %{current_state: :awaiting_payment, awaiting_payment_hold: %{} = hold} ->
        seat = SeatView.for_participant(participant_id)

        socket =
          socket
          |> assign_paid_seat(seat, participant_id)
          |> assign(:meeting_uid, nil)
          |> assign(:name, hold.name)
          |> assign(:email, hold.email)
          |> assign(:paid_payment, BookingPayments.payment_for_participant(participant_id))
          |> assign_paid_package(hold)
          |> Runtime.forget_payment_wait()
          |> BookingSuccess.prepare(booked_seat(seat), %{name: hold.name, email: hold.email})

        {:noreply,
         socket |> Runtime.transition_to(:confirmation, %{}) |> BookingSuccess.dispatch()}

      _not_waiting_for_a_seat ->
        {:noreply, socket}
    end
  end

  defp booked_seat({:ok, seat}), do: seat
  defp booked_seat({:error, :not_found}), do: nil

  # The first date's hold stands for a whole package, whose confirmation
  # lists every date.
  defp assign_paid_package(socket, %{series_id: series_id}) when is_binary(series_id) do
    case BookingSeries.get_booked(series_id) do
      {:ok, %{series: series, meetings: meetings}} ->
        assign(socket, series: series, series_meetings: meetings)

      {:error, :not_found} ->
        socket
    end
  end

  defp assign_paid_package(socket, _single_seat), do: socket

  defp assign_paid_seat(socket, {:ok, seat}, _participant_id) do
    socket
    |> assign(:seat_token, seat_token(seat))
    |> assign(:meeting_status, seat.status)
    |> BookingLocation.assign_booked(seat)
  end

  defp assign_paid_seat(socket, {:error, :not_found}, participant_id) do
    Logger.warning("Paid seat not found for its confirmation", participant_id: participant_id)

    socket
    |> assign(:seat_token, nil)
    |> assign(:meeting_status, nil)
    |> BookingLocation.assign_booked(socket.assigns[:awaiting_payment_meeting] || %{})
  end

  defp seat_token(seat) do
    case Meetings.booker_calendar(seat) do
      {:seat, token} -> token
      _no_seat_entry -> nil
    end
  end

  @doc """
  Handles the `:expired` PubSub broadcast for an embedded paid booking.

  When the Stripe Checkout session expires (attendee closed the tab,
  30 minutes elapsed, etc.) we send the booker back to the moment
  collecting the attendee (the classic booking step) with a flash so they
  can try again, and stop listening for that meeting's payment broadcasts.
  A held group seat's `:expired` comes on its hold's topic, and ends its
  wait the same way (`Runtime.forget_payment_wait/1` forgets the hold too).

  The same message ends the wait for a payment that did go through but could
  book nothing (the booking had started, say) and is refunded, so the flash
  says which it was.

  A page that found the wait again after a reconnect (`PaymentWait`) has not
  been through the steps before it, so it arrives on the choices its URL kept
  (`LiveHelpers.Mount.arrive/2`).
  """
  @spec handle_payment_expired(Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_payment_expired(socket) do
    case socket.assigns do
      %{current_state: :awaiting_payment, awaiting_payment_meeting: %{} = meeting} ->
        payment = awaited_payment(socket.assigns[:awaiting_payment_hold], meeting)
        resumed_params = socket.assigns[:resumed_payment_params]

        socket =
          socket
          |> Runtime.forget_payment_wait()
          |> assign(:submission_processed, false)
          |> put_flash(:error, payment_ended_text(payment))

        {:noreply, return_to_attendee(socket, resumed_params)}

      # As with `:paid`, only the wait ends on an expiry: a broadcast repeated
      # once the page has moved on (a later booking, its confirmation) moves
      # nothing.
      _not_waiting ->
        {:noreply, socket}
    end
  end

  defp awaited_payment(%{id: hold_id}, _meeting),
    do: BookingPayments.payment_for_seat_hold(hold_id)

  defp awaited_payment(nil, meeting), do: paid_payment(meeting)

  defp payment_ended_text(%{paid_at: %DateTime{}}), do: PaymentReturnComponents.too_late_text()

  defp payment_ended_text(_unpaid),
    do: dgettext("booking", "Payment was cancelled. Please try booking again.")

  defp return_to_attendee(socket, nil) do
    Runtime.transition_to(
      socket,
      Progress.moment_for(socket.assigns.journey, :attendee),
      %{}
    )
  end

  defp return_to_attendee(socket, resumed_params), do: Mount.arrive(socket, resumed_params)

  @doc """
  Ignores a message the scheduling LiveView has no clause for.

  Without this the process raises, the theme error boundary catches it, and a
  booker part-way through a booking is shown an error page over a message that
  had nothing to do with them. The booking page is public and long-lived, so it
  has to tolerate whatever reaches its mailbox: a late reply from a task whose
  result is no longer wanted, or a library that posts to whichever process
  called it.
  """
  @spec handle_unexpected(Phoenix.LiveView.Socket.t(), term()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_unexpected(socket, message) do
    Logger.warning("Scheduling LiveView ignoring unexpected message",
      message_shape: message_shape(message),
      current_state: socket.assigns[:current_state],
      organizer_user_id: socket.assigns[:organizer_user_id]
    )

    Logger.debug(fn ->
      "Scheduling LiveView ignoring unexpected message (full): " <>
        inspect(message, limit: 50, printable_limit: 200)
    end)

    {:noreply, socket}
  end

  # Logs only what shape the message has — never its content, which on this
  # public, unauthenticated page may carry booker PII (e.g. a stray Swoosh
  # post-delivery message embeds attendee name/email).
  defp message_shape(message) when is_tuple(message) and tuple_size(message) > 0 do
    "{#{inspect(elem(message, 0))}, arity: #{tuple_size(message)}}"
  end

  defp message_shape(message) when is_atom(message), do: inspect(message)
  defp message_shape(message) when is_reference(message), do: "reference"
  defp message_shape(message) when is_pid(message), do: "pid"
  defp message_shape(message) when is_map(message), do: "map"
  defp message_shape(message) when is_list(message), do: "list"
  defp message_shape(_message), do: "other"
end
