defmodule Tymeslot.Auth.AccountDeletion.RefundRaceTest do
  @moduledoc """
  An account being erased while a paid request it holds is released, on real
  connections staged by `Tymeslot.Test.RaceConductor` (see its moduledoc for
  why the module is synchronous and why `on_exit` deletes what it committed).

  A release locks its meeting, then the payment it refunds. The erasure
  updates the host's payments and then deletes the meetings, so it has to
  hold the meetings first: otherwise each ends up waiting for the other and
  Postgres aborts one.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :auth
  @moduletag :payments
  @moduletag :integration
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Tymeslot.Factory
  import Tymeslot.Test.RaceConductor, only: [overlapping: 3, unboxed: 1]

  alias Tymeslot.Auth.AccountDeletion
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.RaceConductor

  setup do
    started_at = DateTime.utc_now()
    now = DateTime.utc_now(:second)

    user = unboxed(fn -> insert(:user) end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(j in Oban.Job, where: j.inserted_at >= ^started_at))
        # The erasure keeps the payment and may clear its host, so by its age.
        Repo.delete_all(from(p in BookingPaymentSchema, where: p.inserted_at >= ^now))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^user.id))
      end)
    end)

    RaceConductor.attach_parking()

    %{user: user, now: now}
  end

  test "a request's release and the erasure do not abort each other", %{user: user, now: now} do
    meeting =
      unboxed(fn ->
        meeting = held(user, now, [])
        insert(:paid_booking_payment, meeting_id: meeting.id, host_user_id: user.id)
        meeting
      end)

    assert_neither_aborted(user, meeting)
  end

  test "nor do a series request's and the erasure", %{user: user, now: now} do
    meeting =
      unboxed(fn ->
        series = insert(:booking_series, organizer_user: user)
        first = held(user, now, series_id: series.id, series_position: 1)

        held(user, now,
          series_id: series.id,
          series_position: 2,
          start_time: DateTime.add(first.start_time, 7, :day),
          end_time: DateTime.add(first.end_time, 7, :day)
        )

        insert(:paid_booking_payment,
          meeting_id: nil,
          series_id: series.id,
          host_user_id: user.id
        )

        first
      end)

    assert_neither_aborted(user, meeting)
  end

  defp held(user, now, attrs) do
    insert(
      :meeting,
      [
        status: :awaiting_approval,
        organizer_user: user,
        organizer_user_id: user.id,
        approval_requested_at: now,
        approval_deadline_at: DateTime.add(now, 24, :hour)
      ] ++ attrs
    )
  end

  defp assert_neither_aborted(user, meeting) do
    {deletion, release} =
      overlapping(
        fn -> outcome(fn -> AccountDeletion.delete_account(user) end) end,
        &payments_update?/1,
        fn -> outcome(fn -> Approval.expire(meeting) end) end
      )

    assert {:ok, %UserSchema{}} = deletion
    assert release == {:error, :not_awaiting_approval}
    assert unboxed(fn -> Repo.get(MeetingSchema, meeting.id) end) == nil
  end

  defp outcome(fun) do
    fun.()
  rescue
    error -> {:raised, error}
  end

  # The write that locks every payment of the host's.
  defp payments_update?(metadata) do
    metadata[:source] == "booking_payments" and
      String.starts_with?(metadata[:query], "UPDATE") and metadata[:query] =~ "host_deleted_at"
  end
end
