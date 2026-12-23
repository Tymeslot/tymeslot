defmodule TymeslotWeb.Themes.Shared.StepEvents do
  @moduledoc """
  Theme-independent event handling for the booking step components.

  Every theme's overview, schedule, booking and confirmation components
  delegate `update/2` and `handle_event/3` here, so the event names a
  template may use, and what each one tells the LiveView, are the same in
  every theme. Events are relayed to the scheduling LiveView as
  `{:step_event, moment, event, data}` under the moment the component
  renders (`moment/1`): its `moment` assign, which `SchedulingPage` gives
  every moment's component, else the step on screen (`:current_state`; an
  outcome's component has no `moment`).
  The custom-questions step has its own module,
  `Shared.CustomQuestions.Events`.

  The canonical events: `choose_duration` (the type, then the way on,
  relayed as `select_duration` and `next_step`), `select_duration`,
  `next_step` (overview); `select_length`, `next_step`, `back_step` (length);
  `select_date`, `select_time`, `toggle_hour`, `change_timezone`,
  `search_timezone`, `toggle_timezone_dropdown`, `close_timezone_dropdown`,
  `prev_month`, `next_month`, `prev_week`, `next_week`, `load_week`, `select_slot`, `first_available_week`,
  `retry_availability`, `back_step`, `next_step` (schedule); `series_set_count`, `series_single` (just the
  slot picked, then the way on, relayed as `series_single` and `next_step`),
  `series_as_series`, `series_add_start`, `series_remove_start`,
  `series_retry`, `series_picker_open`, `series_picker_close`,
  `series_picker_week`, `series_picker_day`, `series_picker_retry`,
  `next_step`, `back_step`
  (series); `validate`, `recover`, `field_blur`, `submit`, `back_step`,
  `select_location`, `select_video_provider`, `select_venue`,
  `location_phone_change`, `toggle_guests`, `close_guests`, `guest_input_change`, `add_guest`,
  `remove_guest`, `change_guest_count` (booking); `answer`, `multi_toggle`, `next_step`, `back_step`
  (questions, relayed by `Shared.CustomQuestions.Events`); `schedule_another`
  (confirmation).

  A theme's own event is named `theme:<name>`: it is relayed untouched as
  `{:step_event, step, "theme:<name>", params}`, and `SchedulingLive` hands
  it to the theme's `handle_theme_event/3` as `<name>`, from any step.
  Anything else is dropped, with one warning per name and page view
  (`log_ignored/3`).
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]

  require Logger

  alias Phoenix.LiveView.Socket
  alias TymeslotWeb.Themes.Shared.BookingLocation

  @doc "Takes the LiveView's assigns, minus the ones a component cannot hold."
  @spec update(map(), Socket.t()) :: {:ok, Socket.t()}
  def update(assigns, socket), do: {:ok, assign(socket, Map.drop(assigns, [:flash, :socket]))}

  @doc "Relays a canonical step event to the scheduling LiveView."
  @spec handle_event(String.t(), map(), Socket.t()) :: {:noreply, Socket.t()}
  # Set submitting state immediately for instant UI feedback — but only when
  # the location picker has an answer the LiveView will accept. An incomplete
  # one is refused without changing any assign this component renders, so a
  # flag set here would have nothing to clear it again.
  #
  # The phone number posts with the form and goes first: a submit cancels the
  # number field's own debounced change, so Enter pressed right after typing
  # would otherwise book with what the page held before.
  def handle_event("submit", %{"booking" => booking_params} = params, socket) do
    socket = relay_phone(socket, params["location_phone"])

    socket
    |> assign(:submitting, BookingLocation.complete?(socket.assigns))
    |> relay(:submit, booking_params)
  end

  # A meeting type chosen where the choice itself is the way on (every
  # shipped overview): the type, then Next, relayed in that order, so the
  # LiveView holds the type before the navigator is asked to move on. A
  # type it refuses (a locked link, an unknown slug) leaves Next to fail as
  # the overview's Next always did.
  def handle_event("choose_duration", %{"duration" => duration}, socket) do
    {:noreply, socket} = relay(socket, :select_duration, duration)
    relay(socket, :next_step, nil)
  end

  # A single session where the series is optional: the choice, then the way
  # on, as `choose_duration` relays its pair.
  def handle_event("series_single", _params, socket) do
    {:noreply, socket} = relay(socket, :series_single, nil)
    relay(socket, :next_step, nil)
  end

  # A theme's own event: relayed with its name and params untouched, for
  # `SchedulingLive` to hand to the theme's hook. The prefix keeps it apart
  # from the canonical names, so a theme can add events but never take one
  # over.
  def handle_event("theme:" <> _name = event, params, socket), do: relay(socket, event, params)

  def handle_event(event, params, socket) do
    case message(event, params) do
      {name, data} ->
        relay(socket, name, data)

      :ignore ->
        log_ignored(socket.assigns, moment(socket.assigns), event)
        {:noreply, socket}
    end
  end

  defp relay_phone(socket, phone) when is_binary(phone) do
    {:noreply, socket} = relay(socket, :location_phone, phone)
    assign(socket, :location_phone, phone)
  end

  defp relay_phone(socket, _not_asked), do: socket

  defp relay(socket, name, data) do
    send(self(), {:step_event, moment(socket.assigns), name, data})
    {:noreply, socket}
  end

  @doc """
  The moment a step component reports itself as: its `moment` assign, which
  `SchedulingPage` gives every moment's component, else the step on screen.
  """
  @spec moment(map()) :: atom() | nil
  def moment(assigns), do: assigns[:moment] || assigns[:current_state]

  # The name comes from the browser: logged truncated, and each page view
  # (one LiveView process: the step components run in it) logs a name once
  # and at most @max_logged names, so a visitor cannot flood the log. The
  # process dictionary is the one place both callers see: the relays hold a
  # component's socket, `SchedulingLive` the LiveView's, in the same process.
  @max_name_length 64
  @max_logged 10
  @logged_key {__MODULE__, :logged}

  @doc """
  Logs a step event the booking flow drops: an unknown or malformed name from
  a step template, or a canonical name sent from a step it does not belong
  to. Called by the relays and by `SchedulingLive`; logs the theme, the step
  and the event name, never the params.
  """
  @spec log_ignored(map(), atom() | nil, String.t() | atom()) :: :ok
  def log_ignored(assigns, step, event) do
    name = event |> to_string() |> String.slice(0, @max_name_length)
    logged = Process.get(@logged_key, MapSet.new())

    if not MapSet.member?(logged, name) and MapSet.size(logged) < @max_logged do
      Process.put(@logged_key, MapSet.put(logged, name))

      Logger.warning("Booking step event ignored",
        theme_id: assigns[:theme_id],
        step: step,
        event: name
      )
    end

    :ok
  end

  defp message("select_duration", %{"duration" => duration}), do: {:select_duration, duration}
  defp message("select_length", %{"minutes" => minutes}), do: {:select_length, minutes}
  defp message("next_step", _params), do: {:next_step, nil}
  defp message("back_step", _params), do: {:back_step, nil}
  defp message("select_date", %{"date" => date}), do: {:select_date, date}
  defp message("select_time", %{"time" => time}), do: {:select_time, time}
  defp message("toggle_hour", %{"hour" => hour}), do: {:toggle_hour, hour}
  defp message("change_timezone", %{"timezone" => timezone}), do: {:change_timezone, timezone}
  defp message("search_timezone", params), do: {:search_timezone, params}
  defp message("toggle_timezone_dropdown", _params), do: {:toggle_timezone_dropdown, nil}
  defp message("close_timezone_dropdown", _params), do: {:close_timezone_dropdown, nil}
  defp message("prev_month", _params), do: {:prev_month, nil}
  defp message("next_month", _params), do: {:next_month, nil}
  defp message("prev_week", _params), do: {:prev_week, nil}
  defp message("next_week", _params), do: {:next_week, nil}
  defp message("load_week", _params), do: {:load_week, nil}
  defp message("select_slot", %{"date" => date, "time" => time}), do: {:select_slot, {date, time}}
  defp message("first_available_week", _params), do: {:first_available_week, nil}
  defp message("retry_availability", _params), do: {:retry_availability, nil}
  defp message("validate", %{"booking" => booking_params}), do: {:validate, booking_params}

  defp message("recover", %{"booking" => _booking_params} = params), do: {:recover, params}

  defp message("field_blur", %{"field" => field}), do: {:field_blur, field}
  defp message("select_location", %{"id" => id}), do: {:select_location, id}
  defp message("select_video_provider", %{"id" => id}), do: {:select_video_provider, id}
  defp message("select_venue", %{"id" => id}), do: {:select_venue, id}

  defp message("location_phone_change", params),
    do: {:location_phone, params["location_phone"] || ""}

  defp message("toggle_guests", _params), do: {:toggle_guests, nil}
  defp message("close_guests", _params), do: {:close_guests, nil}
  defp message("guest_input_change", params), do: {:guest_input, params["guest_email"] || ""}
  defp message("add_guest", params), do: {:add_guest, params["guest_email"] || ""}
  defp message("remove_guest", %{"email" => email}), do: {:remove_guest, email}
  defp message("change_guest_count", %{"change" => "1"}), do: {:guest_count, 1}
  defp message("change_guest_count", %{"change" => "-1"}), do: {:guest_count, -1}
  defp message("schedule_another", _params), do: {:schedule_another, nil}
  defp message("series_set_count", %{"count" => count}), do: {:series_set_count, count}
  defp message("series_as_series", _params), do: {:series_as_series, nil}
  defp message("series_add_start", %{"start" => start}), do: {:series_add_start, start}
  defp message("series_remove_start", %{"start" => start}), do: {:series_remove_start, start}
  defp message("series_retry", _params), do: {:series_retry, nil}
  defp message("series_picker_open", _params), do: {:series_picker_open, nil}
  defp message("series_picker_close", _params), do: {:series_picker_close, nil}
  defp message("series_picker_week", %{"dir" => dir}), do: {:series_picker_week, dir}
  defp message("series_picker_day", %{"date" => date}), do: {:series_picker_day, date}
  defp message("series_picker_retry", _params), do: {:series_picker_retry, nil}
  defp message(_event, _params), do: :ignore
end
