defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.InputTimes do
  @moduledoc """
  The local dates and times entered in the form's fixed dates, read as the
  instants they name, and the notice owed when a clock change makes that
  instant another than the one typed. The zone they are read in is the
  row's own (`InputZone`).
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Utils.DateTimeUtils
  alias Tymeslot.Utils.LocaleFormat
  alias TymeslotWeb.Components.CoreComponents.DateTimePicker.Value
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers

  @doc "`datetime` in `timezone`, as a date and time input holds it."
  @spec to_input(DateTime.t(), String.t()) :: String.t()
  def to_input(datetime, timezone),
    do: datetime |> DateTime.shift_zone!(timezone) |> Calendar.strftime("%Y-%m-%dT%H:%M")

  @doc """
  The instant (UTC) a `"date"` and `"time"` the host entered in `timezone`
  name. A local time the clock change skips or repeats resolves as
  everywhere else in the app (`DateTimeUtils.resolve_local/3`): to the end
  of the gap, or to its first occurrence.
  """
  @spec parse_start(map(), String.t()) :: {:ok, DateTime.t()} | {:error, :invalid_start}
  def parse_start(%{"date" => date, "time" => time}, timezone)
      when is_binary(date) and is_binary(time) do
    with {:ok, date} <- Date.from_iso8601(date),
         {:ok, time} <- Time.from_iso8601(pad_seconds(time)),
         {:ok, local} <- DateTimeUtils.resolve_local(date, time, timezone) do
      {:ok, DateTime.shift_zone!(local, "Etc/UTC")}
    else
      _invalid -> {:error, :invalid_start}
    end
  end

  def parse_start(_input, _timezone), do: {:error, :invalid_start}

  @doc """
  The instant (UTC) a registration close entered in `timezone` names, resolved
  as `parse_start/2` does, or nil for one left empty: at the start.
  """
  @spec parse_close(String.t() | nil, String.t()) ::
          {:ok, DateTime.t() | nil} | {:error, :unfinished_close | :invalid_registration_close}
  def parse_close(value, _timezone) when value in [nil, ""], do: {:ok, nil}

  def parse_close(value, timezone) when is_binary(value) do
    if Value.unfinished(value), do: {:error, :unfinished_close}, else: read_close(value, timezone)
  end

  defp read_close(value, timezone) do
    with [date, time] <- String.split(value, "T", parts: 2),
         {:ok, date} <- Date.from_iso8601(date),
         {:ok, time} <- Time.from_iso8601(pad_seconds(time)),
         {:ok, local} <- DateTimeUtils.resolve_local(date, time, timezone) do
      {:ok, DateTime.shift_zone!(local, "Etc/UTC")}
    else
      _invalid -> {:error, :invalid_registration_close}
    end
  end

  # A time input posts "18:00"; a browser set to show seconds posts
  # "18:00:00".
  defp pad_seconds(time) do
    if String.length(time) == 5, do: time <> ":00", else: time
  end

  @doc """
  What to tell the host when the `"date"` and `"time"` they entered in
  `timezone` is not a plain local time, or nil when it is: a time a
  spring-forward gap skips, which `parse_start/2` saved at the end of the
  gap, or a time a fall-back overlap repeats, which it saved at the first
  occurrence. The rule itself is `DateTimeUtils.resolve_local/3`'s; this only
  reports it.
  """
  @spec clock_change_notice(map(), String.t()) :: String.t() | nil
  def clock_change_notice(%{"date" => date, "time" => time}, timezone)
      when is_binary(date) and is_binary(time) do
    with {:ok, date} <- Date.from_iso8601(date),
         {:ok, time} <- Time.from_iso8601(pad_seconds(time)) do
      date |> DateTime.new(time, timezone) |> notice(date, time)
    else
      _invalid -> nil
    end
  end

  def clock_change_notice(_input, _timezone), do: nil

  defp notice({:gap, _just_before, just_after}, date, time),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "%{time} does not exist on %{on_date} because the clocks go forward, so the time was saved as %{saved}.",
        time: LocalizationHelpers.format_time_by_locale(time),
        on_date: on_date(date),
        saved: LocalizationHelpers.format_time_by_locale(just_after)
      )

  defp notice({:ambiguous, first, _second}, date, time),
    do:
      dgettext(
        "dashboard_meeting_fixed_dates",
        "%{time} happens twice on %{on_date} because the clocks go back, so the earlier one (%{zone}) was saved.",
        time: LocalizationHelpers.format_time_by_locale(time),
        on_date: on_date(date),
        zone: first.zone_abbr
      )

  defp notice(_plain_or_invalid, _date, _time), do: nil

  defp on_date(date) do
    date
    |> LocalizationHelpers.format_date()
    |> LocaleFormat.with_article(:none, Gettext.get_locale(TymeslotWeb.Gettext))
  end
end
