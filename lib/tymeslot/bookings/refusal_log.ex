defmodule Tymeslot.Bookings.RefusalLog do
  @moduledoc """
  Logs a request to change a meeting that the booking rules refused.

  `Tymeslot.Bookings.Policy` answers pages as well as requests and logs
  nothing, so the function that carries out the request passes the verdict
  through here.
  """

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.MeetingSchema

  require Logger

  @doc """
  Returns `verdict` as it is, logging `message` first when it is a refusal.

  The line carries the meeting's id only: its uid, a seat's token and any
  route holding either let whoever reads them manage the booking.
  """
  @spec log(verdict, MeetingSchema.t(), String.t()) :: verdict
        when verdict: :ok | {:error, term()}
  def log(:ok, _meeting, _message), do: :ok

  def log({:error, reason} = refusal, meeting, message) do
    Logger.info(message, meeting_id: meeting.id, reason: LogFormat.reason(reason))
    refusal
  end
end
