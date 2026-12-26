defmodule TymeslotWeb.Live.Scheduling.AvailabilityHelpers do
  @moduledoc """
  The availability fetch lifecycle for the scheduling flow.

  What a page offers is decided by `Tymeslot.Availability.Offer`; this module
  builds the request it answers from the socket (`request/1`), and owns the
  month fetch task: starting it, cancelling a superseded one, and delivering
  its result.
  """

  alias Phoenix.Component
  alias Tymeslot.AppEnv
  alias Tymeslot.Availability.{Calculate, Offer, Schedules}
  alias Tymeslot.Demo
  alias Tymeslot.Infrastructure.Tasks
  alias TymeslotWeb.Live.Scheduling.PreviewMode
  alias TymeslotWeb.Live.Scheduling.SlotReads
  alias TymeslotWeb.Themes.Shared.ChosenLength
  alias TymeslotWeb.Themes.Shared.Components.SessionList
  alias TymeslotWeb.Themes.Shared.PackageBooking

  require Logger

  import Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1]

  @doc """
  The `Tymeslot.Availability.Offer` request for what this page is showing.

  Built once here so the month fetch and the slot fetch cannot describe the
  page differently. The organiser's own look at their page (a preview, or
  signed in as them) is `organiser_view`, so a calendar refusing it is not
  counted as a guest turned away. A plain map, so a fetch task can capture it without
  capturing the socket.
  """
  @spec request(Phoenix.LiveView.Socket.t()) :: Offer.request()
  def request(socket) do
    %{
      profile: socket.assigns.organizer_profile,
      user_timezone: socket.assigns[:user_timezone],
      meeting_type: socket.assigns[:meeting_type],
      reschedule_uid: socket.assigns[:reschedule_meeting_uid],
      reschedule: socket.assigns[:reschedule_context],
      reschedule_seat_token: socket.assigns[:reschedule_seat_token],
      seat_move: socket.assigns[:seat_move_context],
      demo_mode?: Demo.demo_mode?(socket),
      organiser_view: PreviewMode.organiser_viewing?(socket)
    }
  end

  @doc """
  Starts the month availability fetch and marks the socket as loading.

  The result always comes back as a `{ref, result}` message finalised by
  `TymeslotWeb.Themes.Shared.InfoHandlers`, in every environment. There
  is no second finaliser, so no test can pin behaviour production never
  has; see `start_availability_task/1` for the one thing that does vary.
  """
  @spec perform_availability_fetch(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def perform_availability_fetch(socket) do
    start_time = System.monotonic_time()

    socket
    |> assign_loading()
    |> assign(:availability_fetch_start_time, start_time)
    |> start_availability_task()
  end

  defp assign_loading(socket) do
    socket
    |> assign(:month_availability_map, :loading)
    |> assign(:availability_status, :loading)
    |> assign(:month_availability_error, nil)
  end

  @doc """
  Safely initiates an asynchronous month availability fetch if all requirements are met.
  Cancels any existing fetch task before starting a new one (see
  `ensure_month_availability/1` for the exception).

  The page's first render, before the browser connects, shows the month
  loading and starts nothing: its process ends with the response, so nobody
  would receive the answer, and the connected page asks for itself.

  A package has no month to fetch: its dates are read instead
  (`PackageBooking.load/1`).
  """
  @spec fetch_month_availability_async(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def fetch_month_availability_async(socket) do
    if PackageBooking.package?(socket.assigns),
      do: socket |> maybe_cancel_existing_task() |> PackageBooking.load(),
      else: fetch_month(socket)
  end

  defp fetch_month(socket) do
    socket = assign_planned_sessions(socket)

    cond do
      !can_fetch_availability?(socket) -> socket
      connected?(socket) -> socket |> maybe_cancel_existing_task() |> perform_availability_fetch()
      true -> assign_loading(socket)
    end
  end

  @doc """
  Reads a fixed-date type's sessions, listed above its calendar
  (`SessionList`). Loaded with each month fetch and each seat update, the
  moments the page re-reads what it offers, rather than on every render.
  """
  @spec assign_planned_sessions(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_planned_sessions(socket) do
    assign(
      socket,
      :planned_sessions,
      SessionList.load(socket.assigns[:meeting_type], socket.assigns[:user_timezone] || "Etc/UTC")
    )
  end

  @doc """
  `fetch_month_availability_async/1`, unless a fetch asking the very same
  question (request, range on display, meeting length) is still in flight.

  Choosing a meeting type fetches its month, and arriving at the schedule
  right after fetches it again: where the choice is the way on, the two come
  back to back, and the second would cancel the first mid-query for the
  same answer. The arrival keeps the fetch already running instead.
  """
  @spec ensure_month_availability(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def ensure_month_availability(socket) do
    if fetch_in_flight?(socket),
      do: socket,
      else: fetch_month_availability_async(socket)
  end

  defp fetch_in_flight?(socket) do
    socket.assigns[:availability_status] == :loading and
      socket.assigns[:availability_task_ref] != nil and
      socket.assigns[:availability_fetch_key] == fetch_key(socket)
  end

  @doc """
  Checks if all conditions for fetching availability are met.
  """
  @spec can_fetch_availability?(Phoenix.LiveView.Socket.t()) :: boolean()
  def can_fetch_availability?(socket) do
    socket.assigns[:organizer_user_id] &&
      socket.assigns[:organizer_profile] &&
      socket.assigns[:current_year] &&
      socket.assigns[:current_month]
  end

  # Cancels any existing availability fetch task.
  @spec maybe_cancel_existing_task(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  defp maybe_cancel_existing_task(socket) do
    socket =
      if old_task = socket.assigns[:availability_task] do
        duration =
          case socket.assigns[:availability_fetch_start_time] do
            nil -> "unknown"
            start -> "#{System.monotonic_time() - start}ns"
          end

        Logger.debug("Cancelling previous availability fetch task due to user navigation",
          duration: duration,
          user_id: Map.get(socket.assigns, :organizer_user_id),
          month: Map.get(socket.assigns, :current_month),
          year: Map.get(socket.assigns, :current_year)
        )

        Task.shutdown(old_task, :brutal_kill)
        assign(socket, :availability_task, nil)
      else
        socket
      end

    # Always clear the ref so a result already in flight for the previous
    # window is ignored when it arrives.
    assign(socket, :availability_task_ref, nil)
  end

  # The fetch runs in a linked task, or inline under the deterministic
  # harness, and both modes deliver the result identically: a
  # `{ref, {:ok, map}}` / `{ref, {:error, reason}}` message that
  # `TymeslotWeb.Themes.Shared.InfoHandlers` finalises after `mount` and
  # `handle_params/3` have run. There is one finaliser and one ordering
  # whichever mode is selected.
  #
  # `:async_availability_fetch` picks the mode. It defaults to `true`;
  # `config/test.exs` sets it `false` so the result is owned by the test
  # process: a task still in flight when a test ends is killed mid-query
  # and takes the checked-out sandbox connection down with it. It is a
  # named flag rather than an `:environment` comparison so a test can opt
  # back into the task path.
  #
  # `Task.async/1` links, so the task's lifetime is exactly the
  # LiveView's: a booker who closes the tab leaves no month being worked out
  # behind them, only the calendar read it may be waiting for, which fills a
  # cache every visitor shares (`Offer.HostCalendar`). The cost is that a
  # fetch which raises takes the page down with it rather than arriving as a
  # `:DOWN`, which is why `InfoHandlers` has no `:DOWN` handler.
  defp start_availability_task(socket) do
    # Build the request and the range up front so the closure captures plain
    # values, never the socket.
    {request, start_date, end_date, duration_minutes} = key = fetch_key(socket)

    fetch = fn -> Offer.days_in_range(request, start_date, end_date, duration_minutes) end
    socket = assign(socket, :availability_fetch_key, key)

    case SlotReads.charge(socket, :month) do
      {:ok, socket} ->
        if async_fetch?() do
          task = Tasks.async(fetch)

          socket
          |> assign(:availability_task, task)
          |> assign(:availability_task_ref, task.ref)
        else
          # Same message, same mailbox, same arrival point — just computed
          # by this process instead of a task it would have to wait for.
          deliver(socket, fetch.())
        end

      {:error, socket} ->
        deliver(socket, {:error, :rate_limited})
    end
  end

  defp deliver(socket, result) do
    ref = make_ref()
    send(self(), {ref, result})

    socket
    |> assign(:availability_task, nil)
    |> assign(:availability_task_ref, ref)
  end

  # What a month fetch asks: the request, the range on display and the
  # meeting length. Two fetches with the same key answer the same question.
  defp fetch_key(socket) do
    {start_date, end_date} =
      Calculate.display_range(
        socket.assigns.current_year,
        socket.assigns.current_month,
        socket.assigns.week_start
      )

    {request(socket), start_date, end_date, duration_minutes(socket)}
  end

  defp async_fetch?, do: AppEnv.get_env(:tymeslot, :async_availability_fetch, true)

  @doc """
  The meeting length the flow is operating on, in minutes.

  Resolved by `Tymeslot.Availability.Offer.duration_minutes/3`, the resolver
  the booking and reschedule submits share, so the display path and the
  submit path cannot disagree about the duration or its bound. On a type
  offering several lengths it is the one the booker chose; a reschedule keeps
  the booked length.
  """
  @spec duration_minutes(Phoenix.LiveView.Socket.t() | map()) :: pos_integer()
  def duration_minutes(%Phoenix.LiveView.Socket{assigns: assigns}), do: duration_minutes(assigns)

  def duration_minutes(assigns) when is_map(assigns) do
    Offer.duration_minutes(
      assigns[:meeting_type],
      assigns[:duration] || assigns[:selected_duration],
      ChosenLength.minutes(assigns)
    )
  end

  @doc """
  The slot interval the flow is operating on, in minutes, or nil to use the
  meeting type's own duration.

  Resolved by `Tymeslot.Availability.Schedules.slot_interval_minutes/1`, the
  resolver the submit's scheduling config uses too.
  """
  @spec slot_interval_minutes(Phoenix.LiveView.Socket.t()) :: pos_integer() | nil
  def slot_interval_minutes(socket) do
    Schedules.slot_interval_minutes(socket.assigns[:meeting_type])
  end
end
