defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.SeriesHandlers do
  @moduledoc """
  The Series section's form state and its `update_series` event, kept apart
  from the markup in `SeriesSection`.

  The state is the `:series` assign, a map of the schema's series fields plus
  `:fixed` (whether the count is one number), built by `initial/1`. Clicks
  carry `series_action` (`toggle`, `mode`, `fixed`, `single`); the inputs post
  `series[...]`. A change is ignored without access
  (`recurring_bookings_allowed`) and for a mode the type's other settings rule
  out (`SeriesSettings.conflicts/1`), and otherwise auto-saves. The other way
  round, a setting the series rules out cannot be turned on
  (`setting_conflict/2`). A type whose fixed dates are booked as one package
  has none of these controls, so the event changes nothing there
  (`PackageHandlers`).
  `Tymeslot.MeetingTypes.FormValidation` refuses a forged one on save all
  the same.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]

  alias Tymeslot.MeetingTypes.OptionalNumber
  alias Tymeslot.MeetingTypes.SeriesSettings
  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.Autosave

  @default_min 4
  @default_max 8

  @series_fields [
    :series_mode,
    :series_frequency,
    :series_interval,
    :series_min_occurrences,
    :series_max_occurrences,
    :series_required
  ]

  @doc "The `:series` form state for a meeting type, or for a new one (`nil`)."
  @spec initial(map() | nil) :: map()
  def initial(type) do
    type = type || %{}
    min = Map.get(type, :series_min_occurrences) || @default_min
    max = Map.get(type, :series_max_occurrences) || @default_max

    %{
      series_mode: Map.get(type, :series_mode),
      series_frequency: Map.get(type, :series_frequency) || :weekly,
      series_interval: Map.get(type, :series_interval) || 1,
      series_min_occurrences: min,
      series_max_occurrences: max,
      series_required: Map.get(type, :series_required) != false,
      fixed: min == max
    }
  end

  @doc """
  Applies one `update_series` event to the form state and auto-saves. Ignored
  for a change the type's other settings rule out. Without access the only
  change taken is switching a paused series off: the domain allows it, and a
  series left on would rule out making the type invitation-only or giving it
  fixed dates.
  """
  @spec apply_event(map(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def apply_event(_params, %{assigns: %{series: %{series_mode: :package}}} = socket), do: socket

  def apply_event(
        %{"series_action" => "toggle"},
        %{assigns: %{recurring_bookings_allowed: false, series: %{series_mode: mode} = series}} =
          socket
      )
      when mode != nil,
      do: save(socket, %{series | series_mode: nil})

  def apply_event(_params, %{assigns: %{recurring_bookings_allowed: false}} = socket),
    do: socket

  def apply_event(params, %{assigns: assigns} = socket) do
    case change(assigns.series, params, settings(assigns)) do
      series when series == assigns.series -> socket
      series -> save(socket, series)
    end
  end

  defp save(socket, series) do
    socket
    |> assign(:series, series)
    |> assign(:form_errors, Map.drop(socket.assigns.form_errors, @series_fields))
    |> Autosave.maybe_run()
  end

  defp change(series, %{"series_action" => "toggle"}, settings) do
    case series.series_mode do
      nil ->
        mode = Enum.find([:recurring, :flexible], &offerable?(settings, &1))
        %{series | series_mode: mode}

      _on ->
        %{series | series_mode: nil}
    end
  end

  defp change(%{series_mode: on} = series, %{"series_action" => "mode", "mode" => mode}, settings)
       when on != nil and mode in ~w(recurring flexible) do
    mode = String.to_existing_atom(mode)
    if offerable?(settings, mode), do: %{series | series_mode: mode}, else: series
  end

  # Unticking "Fixed number" opens a range, so the maximum moves one above
  # the minimum: left equal, the next load would read it as fixed again.
  defp change(%{fixed: false} = series, %{"series_action" => "fixed"}, _settings),
    do: %{series | fixed: true, series_max_occurrences: series.series_min_occurrences}

  defp change(%{fixed: true} = series, %{"series_action" => "fixed"}, _settings) do
    max = min(series.series_min_occurrences + 1, SeriesSettings.count_bounds().last)
    %{series | fixed: false, series_max_occurrences: max}
  end

  defp change(series, %{"series_action" => "single"}, _settings),
    do: %{series | series_required: not series.series_required}

  defp change(series, %{"series" => inputs}, _settings) when is_map(inputs) do
    series = Enum.reduce(inputs, series, &put_input/2)

    if series.fixed,
      do: %{series | series_max_occurrences: series.series_min_occurrences},
      else: series
  end

  defp change(series, _params, _settings), do: series

  # The rhythm posts as one value, `"<frequency>:<interval>"` (`"weekly:2"`).
  defp put_input({"rhythm", value}, series) when is_binary(value) do
    with [frequency, interval] when frequency in ~w(daily weekly monthly) <-
           String.split(value, ":"),
         interval when is_integer(interval) <- SeriesSettings.parse_count(interval),
         true <- interval in SeriesSettings.intervals() do
      %{
        series
        | series_frequency: String.to_existing_atom(frequency),
          series_interval: interval
      }
    else
      _invalid -> series
    end
  end

  # Counts outside the range are kept, so the changeset's error shows beside
  # what was typed; only text that is no number at all is dropped.
  defp put_input({"min", value}, series),
    do: put_count(series, :series_min_occurrences, SeriesSettings.parse_count(value))

  defp put_input({"max", value}, series),
    do: put_count(series, :series_max_occurrences, SeriesSettings.parse_count(value))

  defp put_input(_other, series), do: series

  defp put_count(series, field, count) when is_integer(count), do: Map.put(series, field, count)
  defp put_count(series, _field, _count), do: series

  # What `SeriesSettings.conflicts/1` reads, from the form's current state.
  # The form's socket calls the group toggle `group_bookings_enabled`, the
  # series section's assigns `group`; either one says whether the type will
  # hold more than one participant.
  defp settings(assigns) do
    type = assigns.type || %{}
    group? = Map.get(assigns, :group_bookings_enabled, Map.get(assigns, :group)) == true

    %{
      one_off: Map.get(type, :one_off) == true,
      invitation_only: Map.get(type, :invitation_only) == true,
      fixed_dates: Map.get(assigns, :fixed_dates) == true,
      requires_email_verification: Map.get(assigns, :requires_email_verification) == true,
      payment_required: Map.get(assigns, :payment_required) == true,
      max_participants: if(group?, do: 2, else: 1)
    }
  end

  defp offerable?(settings, mode), do: mode_conflict(settings, mode) == nil

  # Why `mode` cannot be offered, translated, or nil when it can.
  defp mode_conflict(settings, mode),
    do: settings |> Map.put(:series_mode, mode) |> SeriesSettings.conflicts() |> first_message()

  defp first_message([]), do: nil

  defp first_message([{_field, message} | _rest]),
    do: Gettext.dgettext(TymeslotWeb.Gettext, "errors", message)

  # Each of the form's switches that can conflict with a series, as the
  # settings it leaves behind when turned on.
  @switched_on %{
    fixed_dates: %{fixed_dates: true},
    group_bookings: %{max_participants: 2},
    invitation_only: %{invitation_only: true},
    payment_required: %{payment_required: true},
    requires_email_verification: %{requires_email_verification: true}
  }

  @doc """
  Why `switch` cannot be turned on while the form's series is set up as it is,
  translated, or nil when it can. Only a conflict the switch itself would add
  counts, so one the type already has is not blamed on it. Turning a switch
  off is never ruled out by the series; the caller does not ask then.
  """
  @spec setting_conflict(map(), atom()) :: String.t() | nil
  def setting_conflict(%{series: %{series_mode: mode}} = assigns, switch) do
    current = assigns |> settings() |> Map.put(:series_mode, mode)
    switched_on = Map.merge(current, Map.fetch!(@switched_on, switch))

    first_message(SeriesSettings.conflicts(switched_on) -- SeriesSettings.conflicts(current))
  end

  @doc "`setting_conflict/2` for every switch, keyed by switch."
  @spec setting_conflicts(map()) :: %{atom() => String.t() | nil}
  def setting_conflicts(assigns),
    do: Map.new(@switched_on, fn {switch, _on} -> {switch, setting_conflict(assigns, switch)} end)

  @doc """
  The booking limits too low for one series of this type, worded for the
  form. `booking_limits` is the form's limits as typed, by param name; one that
  is refused is left out, since its input already says what is wrong with it.
  """
  @spec limit_notes(map(), map()) :: [String.t()]
  def limit_notes(series, booking_limits) do
    series
    |> Map.merge(%{
      max_bookings_per_week: limit(booking_limits, :max_bookings_per_week),
      max_bookings_per_month: limit(booking_limits, :max_bookings_per_month)
    })
    |> SeriesSettings.limit_conflicts()
    |> Enum.map(&limit_note/1)
  end

  defp limit(booking_limits, field) do
    case OptionalNumber.check(field, booking_limits[Atom.to_string(field)]) do
      {:ok, limit} -> limit
      {:error, _error} -> nil
    end
  end

  defp limit_note({:per_week, limit, needed}),
    do:
      dgettext(
        "dashboard_booking_series",
        "Your limit of %{limit} bookings per week is lower than the %{needed} sessions a series can book in one week, so some series won't fit.",
        limit: limit,
        needed: needed
      )

  defp limit_note({:per_month, limit, needed}),
    do:
      dgettext(
        "dashboard_booking_series",
        "Your limit of %{limit} bookings per month is lower than the %{needed} sessions a series can book in one month, so some series won't fit.",
        limit: limit,
        needed: needed
      )

  @doc "The schema fields the series state posts, which carry its errors."
  @spec fields() :: [atom()]
  def fields, do: @series_fields

  @doc """
  Why the type's fixed dates cannot be booked as one package with the form's
  other settings, translated, or nil when they can.
  """
  @spec package_conflict(map()) :: String.t() | nil
  def package_conflict(assigns), do: assigns |> settings() |> mode_conflict(:package)

  @doc """
  Why each mode cannot be offered with the form's other settings, translated,
  or nil where it can.
  """
  @spec mode_conflicts(map()) :: %{recurring: String.t() | nil, flexible: String.t() | nil}
  def mode_conflicts(assigns) do
    settings = settings(assigns)

    %{
      recurring: mode_conflict(settings, :recurring),
      flexible: mode_conflict(settings, :flexible)
    }
  end
end
