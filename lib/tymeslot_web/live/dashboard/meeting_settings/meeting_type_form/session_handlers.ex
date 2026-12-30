defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.SessionHandlers do
  @moduledoc """
  Event handling for the meeting-type form's fixed dates
  (`MeetingTypeForm.FixedDatesSection`): the toggle, planning a date,
  editing one (moving it, its length, or when its registration closes), and
  cancelling one. How the dates are booked is handed on to `PackageHandlers`,
  and a one-to-one type's offered times to `OfferedTimeHandlers`.

  The dates are the type's planned sessions (`Tymeslot.Meetings.PlannedSessions`),
  read fresh after every change rather than kept in the form's own state:
  each one is a meeting, with people booked on it, not a form field.
  Times are entered and shown in the host's own time zone; a row being
  filled in keeps the one it was started in (`InputZone`).
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Phoenix.Component
  alias Tymeslot.Clock
  alias Tymeslot.Meetings.{PackageDates, PlannedSessions, Seats}
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.FixedDates
  alias Tymeslot.Profiles
  alias Tymeslot.Validation.Constraints

  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.{
    Autosave,
    InputTimes,
    InputZone,
    OfferedTimeHandlers,
    PackageChoice,
    PackageHandlers,
    SeriesHandlers
  }

  alias TymeslotWeb.Live.Shared.Flash

  @doc "Assigns the type's planned dates, the host's time zone and the input row's state."
  @spec assign_sessions(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_sessions(socket) do
    timezone =
      case socket.assigns[:current_user] do
        %{id: user_id} -> Profiles.get_user_timezone(user_id)
        _no_user -> "Etc/UTC"
      end

    socket
    |> Component.assign(:host_timezone, timezone)
    |> Component.assign(:session_rows, rows(socket.assigns[:type]))
    |> Component.assign(:dates_lock, dates_lock(socket.assigns[:type]))
    |> PackageHandlers.follow_lock()
    |> Component.assign_new(:new_session, fn -> %{} end)
    |> Component.assign_new(:session_error, fn -> nil end)
    |> Component.assign_new(:session_notice, fn -> nil end)
    |> Component.assign_new(:confirming_session_id, fn -> nil end)
    |> Component.assign_new(:confirming_seat_refunds, fn -> nil end)
    |> Component.assign_new(:editing_session, fn -> nil end)
  end

  @doc "Applies one of `MeetingTypeForm.Events.sessions/0` to the form's socket."
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def handle_event("toggle_fixed_dates", _params, socket), do: toggle_fixed_dates(socket)

  def handle_event("choose_dates_booked", params, socket),
    do: PackageHandlers.choose(params, socket)

  def handle_event("update_session_input", params, socket), do: update_input(params, socket)
  def handle_event("add_session", _params, socket), do: add(socket)
  def handle_event("remove_session", %{"id" => id}, socket), do: ask_to_cancel(id, socket)
  def handle_event("cancel_session", %{"id" => id}, socket), do: cancel(id, socket)
  def handle_event("keep_session", _params, socket), do: keep(socket)
  def handle_event("edit_session", %{"id" => id}, socket), do: edit(id, socket)

  def handle_event("update_session_edit", %{"session_edit" => params}, socket)
      when is_map(params) and is_map(socket.assigns.editing_session) do
    editing = socket.assigns.editing_session
    input = Map.merge(editing.input, Map.take(params, ~w(date time length closes_at)))
    Component.assign(socket, :editing_session, %{editing | input: input, error: nil})
  end

  def handle_event("save_session_edit", _params, socket), do: save_edit(socket)

  def handle_event("discard_session_edit", _params, socket),
    do: Component.assign(socket, :editing_session, nil)

  # Any other event of `Events.sessions/0` is an offered time's.
  def handle_event(event, params, socket),
    do: OfferedTimeHandlers.handle_event(event, params, socket)

  @doc "The rows the section lists for `type`: every live planned date, past ones included."
  @spec rows(map() | nil) :: [map()]
  def rows(%{id: id} = type) when is_integer(id) do
    now = Clock.utc_now()
    sessions = PlannedSessions.list(type)
    ids = Enum.map(sessions, & &1.id)
    counts = Seats.counts_by_meeting(ids)
    occupied = Seats.seats_occupied_by_meeting(ids)

    Enum.map(sessions, fn session ->
      %{participants: participants, seats_taken: seats_taken} = counts[session.id]

      %{
        id: session.id,
        start_time: session.start_time,
        end_time: session.end_time,
        length: length_in_minutes(session),
        registration_closes_at: session.registration_closes_at,
        capacity: session.capacity,
        seats_taken: seats_taken,
        # By bookers who have not finished, so not booked yet, but not free.
        seats_held: occupied[session.id] - seats_taken,
        participants: participants,
        past?: DateTime.compare(session.start_time, now) != :gt,
        open?: PlannedSessions.open?(session, now)
      }
    end)
  end

  def rows(_type), do: []

  defp length_in_minutes(session),
    do: DateTime.diff(session.end_time, session.start_time, :minute)

  # Who keeps how the dates of `type` are booked from changing.
  defp dates_lock(%{id: id} = type) when is_integer(id),
    do: if(FixedDates.sessions?(type), do: PackageDates.lock(type))

  defp dates_lock(_type), do: nil

  @doc """
  Whether the form's fixed dates are held on by upcoming planned dates, or
  by a package someone is booked on: neither fixed dates nor group bookings
  can be turned off until those are cancelled
  (`Tymeslot.MeetingTypes.FixedDates.check_sessions_kept/2` and
  `check_package_kept/2`).
  """
  @spec dates_planned?(map()) :: boolean()
  def dates_planned?(assigns) do
    Map.get(assigns, :fixed_dates) == true and
      (PackageHandlers.locked?(assigns) or
         Enum.any?(Map.get(assigns, :session_rows) || [], &(not &1.past?)))
  end

  @spec toggle_fixed_dates(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def toggle_fixed_dates(socket) do
    %{fixed_dates: on?} = assigns = socket.assigns

    if dates_planned?(assigns) or
         (not on? and SeriesHandlers.setting_conflict(assigns, :fixed_dates) != nil) do
      socket
    else
      socket
      |> PackageHandlers.clear()
      |> Component.assign(:fixed_dates, not on?)
      |> Autosave.maybe_run()
    end
  end

  @spec update_input(map(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def update_input(%{"session" => params}, socket) when is_map(params) do
    Component.assign(socket,
      new_session:
        InputZone.type(
          socket.assigns[:new_session] || %{},
          Map.take(params, ~w(date time length closes_at)),
          socket.assigns.host_timezone
        ),
      session_error: nil,
      session_notice: nil
    )
  end

  def update_input(_params, socket), do: socket

  @doc """
  Plans the date in the input row. The type is re-read first: the toggle
  that made it a fixed-date type was saved by autosave, not by this form's
  copy of it.
  """
  @spec add(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def add(socket) do
    %{current_user: %{id: user_id}, type: type} = socket.assigns
    input = socket.assigns[:new_session] || %{}
    timezone = InputZone.zone(input, socket.assigns.host_timezone)

    with %{} = type <- type && MeetingTypes.get_meeting_type(type.id, user_id),
         true <- FixedDates.sessions?(type) || {:error, :not_fixed_dates},
         {:ok, starts_at} <- InputTimes.parse_start(input, timezone),
         {:ok, length} <- parse_length(input["length"]),
         {:ok, closes_at} <- InputTimes.parse_close(input["closes_at"], timezone),
         {:ok, _session} <-
           PlannedSessions.add(type, user_id, starts_at,
             duration_minutes: length || type.duration_minutes,
             registration_closes_at: closes_at
           ) do
      socket
      |> Component.assign(
        new_session: %{},
        session_error: nil,
        session_notice: InputTimes.clock_change_notice(input, timezone)
      )
      |> assign_sessions()
    else
      {:error, reason} ->
        socket |> assign_sessions() |> refuse(reason)

      _no_type ->
        Component.assign(socket,
          session_error: error_message(:not_fixed_dates),
          session_notice: nil
        )
    end
  end

  @doc """
  Cancels a date nobody is booked on at once, and asks first otherwise. The
  count is read at the click, not from the rows on screen, so a date someone
  booked a moment ago asks too; the rows are refreshed with it, so the
  question names everyone booked, and the paid seats the cancellation
  refunds (`PlannedSessions.seat_refunds/1`). A date of a package someone is
  booked on cannot be cancelled (`PackageDates.check_can_cancel/2`), so it is
  refused rather than asked about.
  """
  @spec ask_to_cancel(String.t(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def ask_to_cancel(id, socket) do
    case owned_session(socket, id) do
      nil ->
        socket

      session ->
        if PlannedSessions.participant_count(session) == 0 or
             PackageDates.check_can_cancel(session) != :ok do
          cancel(id, socket)
        else
          socket
          |> Component.assign(
            confirming_session_id: id,
            confirming_seat_refunds: PlannedSessions.seat_refunds([session])
          )
          |> assign_sessions()
        end
    end
  end

  @spec keep(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def keep(socket),
    do: Component.assign(socket, confirming_session_id: nil, confirming_seat_refunds: nil)

  @doc """
  Cancels a planned date of this type, telling everyone booked on it and
  refunding every paid seat in full. A cancellation that fails says so.
  """
  @spec cancel(String.t(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def cancel(id, socket) do
    with %{} = session <- owned_session(socket, id),
         {:error, reason} <- PlannedSessions.cancel(session, socket.assigns.current_user.id) do
      Flash.error(cancel_error(reason))
    end

    socket
    |> Component.assign(confirming_session_id: nil, confirming_seat_refunds: nil)
    |> assign_sessions()
  end

  defp cancel_error(:package_booked), do: PackageChoice.message(:booked)
  defp cancel_error(:package_held), do: PackageChoice.message(:held)

  defp cancel_error(_reason),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "The date could not be cancelled. Please try again."
      )

  # The planned date `id` of the form's type, re-read and scoped to the host,
  # or nil for an id that is not one of theirs.
  defp owned_session(socket, id) do
    user_id = socket.assigns.current_user.id
    type_id = socket.assigns.type && socket.assigns.type.id

    with %{} = type <- type_id && MeetingTypes.get_meeting_type(type_id, user_id) do
      Enum.find(PlannedSessions.list(type), &(&1.id == id))
    end
  end

  # Opens a row for editing, prefilled with its length and, in the host's time
  # zone, its date, time and registration close (an empty close: at the start).
  # The row keeps that text and the instants it stands for (`filled`).
  defp edit(id, socket) do
    timezone = socket.assigns.host_timezone

    case Enum.find(socket.assigns[:session_rows] || [], &(&1.id == id and not &1.past?)) do
      %{start_time: start_time, length: length, registration_closes_at: closes_at} ->
        [date, time] = start_time |> InputTimes.to_input(timezone) |> String.split("T")
        closes = if closes_at, do: InputTimes.to_input(closes_at, timezone), else: ""

        input =
          InputZone.put(
            %{
              "date" => date,
              "time" => time,
              "length" => Integer.to_string(length),
              "closes_at" => closes
            },
            timezone
          )

        filled = %{input: input, starts_at: start_time, closes_at: closes_at}
        editing = %{id: id, input: input, filled: filled, error: nil}
        Component.assign(socket, :editing_session, editing)

      nil ->
        socket
    end
  end

  # A new date, time or length moves the session, with everyone on it;
  # otherwise only its registration close changes.
  defp save_edit(%{assigns: %{editing_session: %{id: id, input: input} = editing}} = socket) do
    %{current_user: %{id: user_id}, host_timezone: host_timezone} = socket.assigns
    timezone = InputZone.zone(input, host_timezone)

    with {:ok, starts_at} <- edited_start(editing, timezone),
         {:ok, length} <- parse_length(input["length"]),
         {:ok, closes_at} <- edited_close(editing, timezone),
         %{} = session <- owned_session(socket, id),
         {:ok, _session} <- apply_edit(session, user_id, {starts_at, length}, closes_at) do
      socket
      |> Component.assign(
        editing_session: nil,
        session_notice:
          if(start_typed?(editing), do: InputTimes.clock_change_notice(input, timezone))
      )
      |> assign_sessions()
    else
      {:error, reason} ->
        Component.assign(socket, :editing_session, %{editing | error: error_message(reason)})

      _gone ->
        socket |> Component.assign(:editing_session, nil) |> assign_sessions()
    end
  end

  defp save_edit(socket), do: socket

  # A field left as it was filled in keeps its stored instant. Its text is not
  # read again: in the hour a clock change repeats it names two instants, and
  # reading it always gives the first.
  defp edited_start(editing, timezone) do
    if start_typed?(editing),
      do: InputTimes.parse_start(editing.input, timezone),
      else: {:ok, editing.filled.starts_at}
  end

  defp edited_close(editing, timezone) do
    if typed?(editing, ["closes_at"]),
      do: InputTimes.parse_close(editing.input["closes_at"], timezone),
      else: {:ok, editing.filled.closes_at}
  end

  defp start_typed?(editing), do: typed?(editing, ["date", "time"])

  defp typed?(%{input: input, filled: filled}, fields),
    do: Map.take(input, fields) != Map.take(filled.input, fields)

  defp apply_edit(session, user_id, {starts_at, length}, closes_at) do
    new_length? = length not in [nil, length_in_minutes(session)]

    if new_length? or DateTime.compare(starts_at, session.start_time) != :eq do
      with {:error, :time_conflict} when new_length? <-
             PlannedSessions.move(session, user_id, starts_at, closes_at,
               duration_minutes: length
             ),
           do: {:error, :length_conflict}
    else
      PlannedSessions.set_registration_close(session, user_id, closes_at)
    end
  end

  # Left empty, a new date takes the type's own length, and one being edited
  # keeps the length it has.
  defp parse_length(value) when value in [nil, ""], do: {:ok, nil}

  defp parse_length(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {minutes, ""} -> {:ok, minutes}
      _invalid -> {:error, :invalid_duration}
    end
  end

  defp parse_length(_value), do: {:error, :invalid_duration}

  # Reads the package's lock as the rows were just read with it: people
  # booked, or someone booking who may yet give up.
  defp refuse(socket, reason) do
    Component.assign(socket,
      session_error: refusal_message(reason, socket.assigns),
      session_notice: nil
    )
  end

  defp refusal_message(:package_booked, assigns),
    do: PackageChoice.message(assigns.dates_lock || :booked)

  defp refusal_message(reason, _assigns), do: error_message(reason)

  defp error_message(:invalid_start),
    do: dgettext("dashboard_meeting_fixed_dates", "Enter the date and time of the session.")

  defp error_message(:start_in_past),
    do: dgettext("dashboard_meeting_fixed_dates", "The date has to lie in the future.")

  # The picker says under itself which half is missing.
  defp error_message(:unfinished_close), do: nil

  defp error_message(:invalid_registration_close),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "Registration has to close in the future, and no later than the session starts."
      )

  defp error_message(:session_started),
    do: dgettext("dashboard_meeting_fixed_dates", "This date has already started.")

  # The clash may be with a booking the host cannot see (one awaiting its
  # attendee's email verification or payment), so it never claims one is there.
  defp error_message(:time_conflict),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "This time is no longer available. Please choose another time."
      )

  defp error_message(:length_conflict),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "This date can't last that long at this time. Please choose a shorter length or another time."
      )

  defp error_message(:invalid_duration) do
    range = Constraints.duration_minutes_range()

    dgettext(
      "dashboard_meeting_fixed_dates",
      "Enter a length from %{min} to %{max} minutes, in steps of %{step}.",
      min: range.first,
      max: range.last,
      step: Constraints.duration_step_minutes()
    )
  end

  defp error_message(:package_started), do: PackageChoice.message(:started)
  defp error_message(:too_many_dates), do: PackageChoice.message(:too_many)

  defp error_message(:not_fixed_dates),
    do: dgettext("dashboard_meeting_fixed_dates", "Turn on fixed dates and group bookings first.")

  defp error_message(_reason),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "The date could not be planned. Please try again."
      )
end
