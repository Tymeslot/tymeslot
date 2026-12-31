defmodule Tymeslot.Meetings.MeetingTransitionRaceTest do
  @moduledoc """
  A booking held for verification that its attendee confirms as the expiry
  sweep releases it, on real connections staged by
  `Tymeslot.Test.RaceConductor` (see its moduledoc for why the module is
  synchronous and why `on_exit` deletes what it committed).
  """

  use Tymeslot.DataCase, async: false

  @moduletag :meetings
  @moduletag :integration
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Tymeslot.Test.RaceConductor, only: [overlapping: 3, unboxed: 1]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingTransitionQueries
  alias Tymeslot.Test.RaceConductor

  setup do
    held = unboxed(fn -> insert(:meeting, status: :awaiting_verification) end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(m in MeetingSchema, where: m.id == ^held.id))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^held.organizer_user_id))
      end)
    end)

    RaceConductor.attach_parking()
    %{held: held}
  end

  test "the transition that comes second finds the booking no longer held", %{held: held} do
    transition = fn status ->
      Repo.transaction(fn ->
        MeetingTransitionQueries.transition_from_awaiting_verification(held.id, status: status)
      end)
    end

    assert {{:ok, {:ok, %{status: :confirmed}}}, {:ok, {:error, :not_awaiting_verification}}} =
             overlapping(
               fn -> transition.(:confirmed) end,
               &update_of_meetings?/1,
               fn -> transition.(:expired) end
             )

    assert unboxed(fn -> Repo.reload!(held).status end) == :confirmed
  end

  defp update_of_meetings?(meta),
    do: meta[:source] == "meetings" and String.starts_with?(meta[:query], "UPDATE")
end
