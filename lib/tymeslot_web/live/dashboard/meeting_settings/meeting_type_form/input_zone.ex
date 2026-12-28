defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.InputZone do
  @moduledoc """
  The time zone a row of date and time inputs in the form's fixed dates is
  read in.

  The form reads the host's zone again with its dates, and it may have
  changed in another tab since the row was filled in. A row therefore keeps
  the zone it was filled in with, under `"timezone"` in its input: read in the
  new one, the same date and time would name another instant.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  @doc "`input`, whose times are in `timezone`."
  @spec put(map(), String.t()) :: map()
  def put(input, timezone), do: Map.put(input, "timezone", timezone)

  @doc """
  `input` with the fields in `params` typed over it. The first date or time
  typed fixes the zone, as `host_timezone`, the one the form names at that
  moment; a row emptied again has none.
  """
  @spec type(map(), map(), String.t()) :: map()
  def type(input, params, host_timezone) do
    typed = input |> Map.delete("timezone") |> Map.merge(params)

    if typed |> Map.delete("length") |> Enum.all?(fn {_field, value} -> value == "" end),
      do: typed,
      else: put(typed, zone(input, host_timezone))
  end

  @doc "The zone the times of `input` are read in: its own, or else the host's."
  @spec zone(map(), String.t()) :: String.t()
  def zone(input, host_timezone), do: input["timezone"] || host_timezone

  attr :input, :map, required: true
  attr :host_timezone, :string, required: true
  attr :testid, :string, required: true

  @doc "Names the zone of a row filled in before the host's changed."
  @spec zone_note(map()) :: Phoenix.LiveView.Rendered.t()
  def zone_note(assigns) do
    assigns = assign(assigns, :timezone, zone(assigns.input, assigns.host_timezone))

    ~H"""
    <p
      :if={@timezone != @host_timezone}
      class="w-full text-token-sm font-medium text-amber-700"
      role="status"
      data-testid={@testid}
    >
      {dgettext(
        "dashboard_meeting_fixed_dates",
        "Your time zone has changed. The times you are entering here are still in %{timezone}.",
        timezone: @timezone
      )}
    </p>
    """
  end
end
