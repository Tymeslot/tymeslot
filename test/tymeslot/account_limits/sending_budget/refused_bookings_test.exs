defmodule Tymeslot.AccountLimits.SendingBudget.RefusedBookingsTest do
  @moduledoc """
  Bookings an account's sending budget refused: counted for the owner's
  dashboard notice until dismissed or a week old, with the owner emailed at
  most once a day, and the time the budget has room again.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :security

  import Tymeslot.Factory

  alias Tymeslot.AccountLimits.SendingBudget.RefusedBookings
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Workers.EmailWorker

  @t0 ~U[2026-12-10 09:00:00Z]

  setup do
    %{user: insert(:user)}
  end

  defp notices_sent(user),
    do:
      all_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_bookings_refused_by_sending_limit", "user_id" => user.id}
      )

  describe "record/2" do
    test "counts each refusal and emails the owner at most once a day", %{user: user} do
      assert :ok = RefusedBookings.record(user.id, @t0)
      assert :ok = RefusedBookings.record(user.id, DateTime.add(@t0, 23, :hour))

      assert length(notices_sent(user)) == 1
      assert RefusedBookings.notice(user.id, DateTime.add(@t0, 23, :hour)).count == 2

      assert :ok = RefusedBookings.record(user.id, DateTime.add(@t0, 25, :hour))

      assert length(notices_sent(user)) == 2
    end

    test "keeps each account's refusals apart", %{user: user} do
      other = insert(:user)

      assert :ok = RefusedBookings.record(user.id, @t0)
      assert :ok = RefusedBookings.record(other.id, @t0)

      assert length(notices_sent(user)) == 1
      assert length(notices_sent(other)) == 1
      assert RefusedBookings.notice(other.id, @t0).count == 1
    end
  end

  describe "notice/2" do
    test "is nil when no booking was refused", %{user: user} do
      assert RefusedBookings.notice(user.id, @t0) == nil
    end

    test "says how many were refused and when the latest was", %{user: user} do
      later = DateTime.add(@t0, 2, :hour)
      RefusedBookings.record(user.id, @t0)
      RefusedBookings.record(user.id, later)

      assert %{count: 2, last_refused_at: ^later} = RefusedBookings.notice(user.id, later)
    end

    test "goes once dismissed, and comes back with the next refusal", %{user: user} do
      RefusedBookings.record(user.id, @t0)

      assert :ok = RefusedBookings.dismiss(user.id)
      assert RefusedBookings.notice(user.id, @t0) == nil

      RefusedBookings.record(user.id, DateTime.add(@t0, 1, :hour))
      assert RefusedBookings.notice(user.id, DateTime.add(@t0, 1, :hour)).count == 1
    end

    test "goes a week after the latest refusal", %{user: user} do
      RefusedBookings.record(user.id, @t0)

      assert RefusedBookings.notice(user.id, DateTime.add(@t0, 6, :day))
      assert RefusedBookings.notice(user.id, DateTime.add(@t0, 8, :day)) == nil
    end

    test "says no time while the budget has room, and when it has room once spent", %{
      user: user
    } do
      now = DateTime.utc_now()
      RefusedBookings.record(user.id, now)

      assert RefusedBookings.notice(user.id, now).room_at == nil

      assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 30)
      room_at = RefusedBookings.notice(user.id, now).room_at

      assert DateTime.diff(room_at, now, :second) in 3_590..3_600
    end
  end
end
