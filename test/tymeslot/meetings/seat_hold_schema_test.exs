defmodule Tymeslot.Meetings.SeatHoldSchemaTest do
  use Tymeslot.DataCase, async: true

  @moduletag :meetings
  @moduletag :database

  alias Ecto.UUID
  alias Tymeslot.Meetings.SeatHoldQueries
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.Repo

  defp hold_attrs(meeting, email) do
    %{
      meeting_id: meeting.id,
      start_time: DateTime.utc_now(:second),
      seats: 1,
      expires_at: DateTime.add(DateTime.utc_now(:second), 30, :minute),
      name: "Ann",
      email: email,
      timezone: "Europe/Zurich",
      locale: "en"
    }
  end

  defp insert_hold(meeting, email) do
    meeting |> hold_attrs(email) |> SeatHoldSchema.create_changeset() |> Repo.insert()
  end

  test "one live hold per email per meeting" do
    meeting = insert(:group_meeting)
    assert {:ok, _hold} = insert_hold(meeting, "Ann@example.com")

    assert {:error, changeset} = insert_hold(meeting, "ann@example.com")
    assert %{email: [_message]} = errors_on(changeset)
  end

  test "a released hold frees its email" do
    meeting = insert(:group_meeting)
    {:ok, first} = insert_hold(meeting, "Ann@example.com")
    assert %SeatHoldSchema{status: :released} = SeatHoldQueries.release(first.id, :expired)

    assert {:ok, _hold} = insert_hold(meeting, "ann@example.com")
  end

  test "released needs a reason" do
    hold = insert(:seat_hold)

    assert_raise Postgrex.Error, ~r/seat_holds_released_has_reason/, fn ->
      Repo.query!("UPDATE seat_holds SET status = 'released' WHERE id = $1", [
        UUID.dump!(hold.id)
      ])
    end
  end

  test "seats must be at least one" do
    meeting = insert(:group_meeting)

    changeset =
      SeatHoldSchema.create_changeset(%{hold_attrs(meeting, "a@example.com") | seats: 0})

    refute changeset.valid?
    assert %{seats: [_message]} = errors_on(changeset)
  end

  test "a hold needs the contact details a participant needs" do
    meeting = insert(:group_meeting)

    changeset =
      meeting
      |> hold_attrs("not-an-email")
      |> Map.merge(%{timezone: nil, locale: "xx"})
      |> SeatHoldSchema.create_changeset()

    refute changeset.valid?

    assert %{timezone: [_timezone_error], locale: [_locale_error], email: [_email_error]} =
             errors_on(changeset)
  end

  test "a hold normalises its email like a participant" do
    meeting = insert(:group_meeting)
    {:ok, hold} = insert_hold(meeting, "  Ann@Example.com ")
    assert hold.email == "ann@example.com"
  end

  test "an unknown meeting is a changeset error" do
    attrs = %{hold_attrs(%{id: UUID.generate()}, "a@example.com") | meeting_id: UUID.generate()}

    assert {:error, changeset} = attrs |> SeatHoldSchema.create_changeset() |> Repo.insert()
    assert %{meeting_id: [_message]} = errors_on(changeset)
  end

  describe "a hold for one date of a series" do
    defp insert_series_hold(series_id, position) do
      :group_meeting
      |> insert()
      |> hold_attrs("ann@example.com")
      |> Map.merge(%{series_id: series_id, series_position: position})
      |> SeatHoldSchema.create_changeset()
      |> Repo.insert()
    end

    test "records its series and position, one hold per position" do
      series = insert(:booking_series, mode: :package, frequency: nil, interval: nil)

      assert {:ok, %{series_position: 1} = hold} = insert_series_hold(series.id, 1)
      assert Repo.preload(hold, :series).series.mode == :package
      assert {:ok, _second_date} = insert_series_hold(series.id, 2)

      assert {:error, changeset} = insert_series_hold(series.id, 2)
      assert %{series_position: [_message]} = errors_on(changeset)
    end

    test "an unknown series is a changeset error" do
      assert {:error, changeset} = insert_series_hold(UUID.generate(), 1)
      assert %{series_id: [_message]} = errors_on(changeset)
    end

    test "outlives its series" do
      series = insert(:booking_series)
      {:ok, hold} = insert_series_hold(series.id, 1)

      Repo.delete!(series)

      assert Repo.reload!(hold).series_id == nil
    end
  end

  test "deleting the meeting deletes its holds and keeps the payment" do
    meeting = insert(:group_meeting)
    hold = insert(:seat_hold, meeting: meeting)
    payment = insert(:booking_payment, meeting: meeting, seat_hold: hold, seat_payment: true)

    Repo.delete!(meeting)

    refute Repo.get(SeatHoldSchema, hold.id)
    reloaded = Repo.reload!(payment)
    assert reloaded.meeting_id == nil
    assert reloaded.seat_hold_id == nil
  end
end
