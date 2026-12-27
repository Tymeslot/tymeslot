defmodule Tymeslot.Meetings.AttendeeNotifications.EventSnapshot do
  @moduledoc """
  An event as an update email describes it, in the email job's JSON args, for
  an event whose cached row will be gone when the job runs. Read back by
  `Tymeslot.Notifications.Email.CalendarEventDetails.snapshot_event/1`.
  """

  @doc "The snapshot of `event`, a cached row or the grid's copy of one."
  @spec to_arg(map()) :: map()
  def to_arg(event) do
    %{
      "uid" => Map.get(event, :uid),
      "summary" => Map.get(event, :summary) || Map.get(event, :title),
      "location" => Map.get(event, :location),
      "description" => Map.get(event, :description),
      "video_link" => Map.get(event, :video_link) || Map.get(event, :attendee_video_url),
      "all_day" => Map.get(event, :all_day) == true,
      "start_at" => iso(Map.get(event, :start_at) || Map.get(event, :start_time)),
      "end_at" => iso(Map.get(event, :end_at) || Map.get(event, :end_time)),
      "start_date" => iso(Map.get(event, :start_date)),
      "end_date" => iso(Map.get(event, :end_date))
    }
  end

  defp iso(nil), do: nil
  defp iso(iso) when is_binary(iso), do: iso
  defp iso(%module{} = value), do: module.to_iso8601(value)
end
