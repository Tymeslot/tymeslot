defmodule Tymeslot.Meetings.CommittedStepTest do
  @moduledoc """
  A crash in a step after a meeting's transition goes no further, unless the
  step ran inside a transaction, where nothing has committed yet.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :meetings

  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Meetings.CommittedStep
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo

  test "a crash after the commit is kept from the caller" do
    assert :ok = CommittedStep.run(insert(:meeting), "test step", fn -> raise "boom" end)
  end

  test "a crash inside a transaction rolls it back" do
    meeting = insert(:meeting, status: :confirmed)

    assert_raise RuntimeError, "boom", fn ->
      Repo.transaction(fn ->
        cancelled = meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
        CommittedStep.run(cancelled, "test step", fn -> raise "boom" end)
      end)
    end

    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
  end
end
