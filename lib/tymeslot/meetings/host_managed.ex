defmodule Tymeslot.Meetings.HostManaged do
  @moduledoc """
  Meetings only their host manages (`meetings.managed_by_host`): those
  confirmed from a poll, and those the host makes in their calendar without
  a main participant. Such a meeting has no booker. Its attendee is
  a guest like everyone else, so they are sent no booking emails and the
  public cancel and reschedule pages refuse it; the host moves it from the
  dashboard instead (`Tymeslot.Bookings.HostMove.move/3`).

  The schema delegates `managed_by_host?/1` here.
  """

  @doc "Whether only the host manages `meeting`."
  @spec managed?(map()) :: boolean()
  def managed?(%{managed_by_host: true}), do: true
  def managed?(_meeting), do: false
end
