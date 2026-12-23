defmodule TymeslotWeb.Live.Scheduling.Handlers.SlotFetchingHandlerComponent do
  @moduledoc """
  Specialized handler for slot fetching operations in scheduling themes.

  This handler provides common slot fetching functionality that can be used across
  different themes, eliminating code duplication while maintaining theme independence.

  ## Usage

      alias TymeslotWeb.Live.Scheduling.Handlers.SlotFetchingHandlerComponent

      # In your theme's handle_info callback:
      def handle_info({:fetch_available_slots, date, duration, timezone}, socket) do
        case SlotFetchingHandlerComponent.fetch_available_slots(socket, date, duration, timezone) do
          {:ok, updated_socket} -> {:noreply, updated_socket}
          {:error, error_socket} -> {:noreply, error_socket}
        end
      end

  ## Available Functions

  - `fetch_available_slots/4` - Fetch available time slots for a given date
  - `maybe_reload_slots/1` - Conditionally reload slots if date is selected
  - `load_slots/2` - Load slots for a specific date
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]

  require Logger

  alias Tymeslot.Availability.Offer
  alias Tymeslot.Bookings.Errors
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias TymeslotWeb.Components.MeetingUtils
  alias TymeslotWeb.Live.Scheduling.AvailabilityHelpers
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingErrorMessage
  alias TymeslotWeb.Live.Scheduling.SlotReads
  alias TymeslotWeb.Live.Scheduling.Telemetry
  alias TymeslotWeb.Themes.Shared.PackageBooking

  @doc """
  Fetches available slots for a given date and timezone.

  The `duration` argument is accepted for message-contract compatibility
  with callers but is not used to select the fetch: the duration is always
  resolved from the socket via `AvailabilityHelpers.duration_minutes/1`, so
  the offered slots can't drift from the duration the domain will validate
  against.

  This function:
  1. Calls the backend to get available slots
  2. Updates the socket with slots or error state
  3. Clears loading state

  ## Examples

      case SlotFetchingHandlerComponent.fetch_available_slots(socket, date, _duration, "America/New_York") do
        {:ok, updated_socket} -> {:noreply, updated_socket}
        {:error, error_socket} -> {:noreply, error_socket}
      end
  """
  @spec fetch_available_slots(
          Phoenix.LiveView.Socket.t(),
          String.t(),
          term(),
          String.t()
        ) :: {:ok, Phoenix.LiveView.Socket.t()} | {:error, Phoenix.LiveView.Socket.t()}
  def fetch_available_slots(socket, date, _duration, timezone) do
    case SlotReads.charge(socket, :day) do
      {:ok, socket} ->
        read_slots(socket, date, timezone)

      {:error, socket} ->
        Telemetry.slots_loaded(socket, :day, {:error, :rate_limited})
        {:error, assign_failure(socket, :rate_limited)}
    end
  end

  defp read_slots(socket, date, timezone) do
    # `request/1` computes demo mode fresh from the socket rather than reading
    # a `:demo_mode` assign: nothing in Core ever sets one, so reading the
    # assign always resolved to `nil`, silently disabling demo detection. The
    # timezone is the one the fetch message names.
    request = %{AvailabilityHelpers.request(socket) | user_timezone: timezone}

    # Single resolver for display and submit, so the offered slots can't
    # drift from the duration the domain will validate against.
    duration_to_fetch = AvailabilityHelpers.duration_minutes(socket)

    # `:expanded_hour` is deliberately left untouched here. Resetting it on
    # every fetch would spring a deliberately collapsed `:none` back open on
    # a refetch the booker did not ask for (a timezone change, a lost-slot
    # retry): those call this function for the *same* date, and it has
    # nothing to do with the booker's previous hour selection. An explicit
    # date pick — the one case that must reset it, since the open hour would
    # describe a grid that no longer applies — resets it at the point the
    # booker makes that choice, in `Journey.Facts.Slot`'s `select_date/2`.
    outcome = Offer.slots_for_date(request, date, duration_to_fetch)
    Telemetry.slots_loaded(socket, :day, outcome)

    case outcome do
      {:ok, slots} ->
        socket =
          socket
          # One seat-aware shape on the socket whatever the domain returned
          # (plain times for a solo type, seat counts for a group one).
          |> assign(:available_slots, MeetingUtils.normalize_slot_list(slots))
          |> assign(:slot_interval_minutes, AvailabilityHelpers.slot_interval_minutes(socket))
          |> assign(:duration_minutes, duration_to_fetch)
          |> assign(:loading_slots, false)
          |> assign(:calendar_error, nil)

        {:ok, socket}

      {:error, reason} ->
        Logger.log(failure_level(reason), "Failed to fetch available slots",
          reason: LogFormat.reason(reason)
        )

        {:error, assign_failure(socket, reason)}
    end
  end

  # A slow calendar server is a wait that ended as designed, not a fault.
  defp failure_level(:calendar_slow), do: :warning
  defp failure_level(_reason), do: :error

  # The message names no provider or parser: this is the most
  # conversion-critical screen in the product, and a booker can act on "try
  # again" but not on a parser. Only an organiser calendar that could not be
  # read is said to be that, so the booker knows retrying may not help; the
  # reason itself is logged, where the person who can act on it will look.
  defp assign_failure(socket, reason) do
    socket
    |> assign(:available_slots, [])
    |> assign(:slot_interval_minutes, AvailabilityHelpers.slot_interval_minutes(socket))
    |> assign(:duration_minutes, AvailabilityHelpers.duration_minutes(socket))
    |> assign(:loading_slots, false)
    |> assign(:calendar_error, slot_fetch_error_message(socket, reason))
  end

  @doc """
  Conditionally reloads slots if a date is currently selected.

  This function checks if there's a selected date and triggers slot reloading
  if necessary. Useful after timezone changes or other state updates.

  ## Examples

      {:ok, socket} = SlotFetchingHandlerComponent.maybe_reload_slots(socket)
  """
  @spec maybe_reload_slots(Phoenix.LiveView.Socket.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()}
  def maybe_reload_slots(socket) do
    # A package's day has no times to choose from (`PackageBooking`).
    case {PackageBooking.package?(socket.assigns), socket.assigns[:selected_date]} do
      {true, _date} ->
        {:ok, socket}

      {false, nil} ->
        {:ok, socket}

      {false, selected_date} ->
        duration = socket.assigns[:duration] || socket.assigns[:selected_duration]
        timezone = socket.assigns[:user_timezone]

        socket =
          socket
          |> assign(:loading_slots, true)
          |> assign(:calendar_error, nil)
          |> tap(fn _client ->
            send(self(), {:fetch_available_slots, selected_date, duration, timezone})
          end)

        {:ok, socket}
    end
  end

  @doc """
  Loads slots for a specific date.

  This is a convenience function that sends a message to trigger slot fetching.

  ## Examples

      SlotFetchingHandlerComponent.load_slots(socket, "2024-01-15")
  """
  @spec load_slots(Phoenix.LiveView.Socket.t(), String.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()}
  def load_slots(socket, date) do
    duration = socket.assigns[:duration] || socket.assigns[:selected_duration]
    timezone = socket.assigns[:user_timezone]

    send(self(), {:fetch_available_slots, date, duration, timezone})

    socket =
      socket
      |> assign(:loading_slots, true)
      |> assign(:calendar_error, nil)

    {:ok, socket}
  end

  # A host calendar that could not be read gets its own message, the one the
  # submit shows for the same failure: every date would fail the same way, so
  # the booker is told to come back rather than to keep picking dates. One
  # whose credentials were refused will not come back by itself, so its
  # message promises nothing. One that is only slow is usually read by the next
  # try, so it is worded as the month's notice is, without sending them away.
  @doc """
  The booker-facing message for a failed availability read on the page of the
  organiser `socket` holds. Shared by the day's slot fetch and the week view.
  """
  @spec slot_fetch_error_message(Phoenix.LiveView.Socket.t(), term()) :: String.t()
  def slot_fetch_error_message(_socket, :calendar_slow),
    do: dgettext("booking", "Calendar is loading slowly")

  def slot_fetch_error_message(socket, reason) do
    case Errors.classify_availability_error(reason, socket.assigns[:organizer_user_id]) do
      unreadable when unreadable in [:availability_unverifiable, :host_calendar_disconnected] ->
        BookingErrorMessage.message(unreadable)

      _other ->
        dgettext("booking", "No time slots could be loaded. Please try again.")
    end
  end
end
