defmodule Tymeslot.AccountLimits.SendingBudget.RefusedBookings do
  @moduledoc """
  Tells an account's owner about the bookings its sending budget refused.

  A visitor who brings guests to a booking on the account's pages invites
  them in the owner's name, so a spent budget refuses the booking
  (`Tymeslot.Bookings.GuestBudget`), and only the visitor is there to be
  told. Each such refusal is recorded (`record/2`). The owner's dashboard
  shows a notice about them until it is dismissed, or a week has passed
  since the latest (`notice/2`, `dismiss/1`), and the owner is emailed about
  them at most once a day, the longest window the budget counts over.

  Recording is best-effort: the visitor has been refused whatever happens
  here, so a failure is logged and nothing more. The email's claim and its
  job are written in one transaction, so a job that cannot be inserted
  leaves the claim for the next refusal.
  """

  require Logger

  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.AccountLimits.SendingBudget.RefusedBookingQueries
  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Repo

  @notice_window_hours 24
  @shown_days 7

  @typedoc """
  What the dashboard says: how many bookings were refused since the notice
  was last dismissed, when the latest was, and when the budget has room for
  an invitation again (nil when it has room now).
  """
  @type notice :: %{
          count: pos_integer(),
          last_refused_at: DateTime.t(),
          room_at: DateTime.t() | nil
        }

  @doc """
  Records that a booking on the pages of the account `user_id` was refused
  at `now` by its sending budget, and emails the owner unless they were
  emailed about it in the last 24 hours.
  """
  @spec record(pos_integer(), DateTime.t()) :: :ok
  def record(user_id, now \\ Clock.utc_now()) when is_integer(user_id) and user_id > 0 do
    :ok = RefusedBookingQueries.record(user_id, now)

    case Repo.transaction(fn -> claim_and_schedule(user_id, now) end) do
      {:ok, _claimed} -> :ok
      {:error, reason} -> log_failure(user_id, reason)
    end
  rescue
    error -> log_failure(user_id, error)
  end

  defp claim_and_schedule(user_id, now) do
    cutoff = DateTime.add(now, -@notice_window_hours, :hour)

    if RefusedBookingQueries.claim_notice(user_id, cutoff, now) do
      case EmailScheduler.schedule_bookings_refused_by_sending_limit(user_id) do
        :ok -> true
        {:error, reason} -> Repo.rollback(reason)
      end
    else
      false
    end
  end

  defp log_failure(user_id, reason) do
    Logger.warning("Booking refused by the sending budget not recorded",
      user_id: user_id,
      error: LogFormat.reason(reason)
    )

    :ok
  end

  @doc """
  The notice for the account `user_id` at `now`, or nil when no booking was
  refused since it was last dismissed, or none in the last week.
  """
  @spec notice(pos_integer(), DateTime.t()) :: notice() | nil
  def notice(user_id, now \\ Clock.utc_now()) when is_integer(user_id) do
    case RefusedBookingQueries.undismissed(user_id, DateTime.add(now, -@shown_days, :day)) do
      nil ->
        nil

      refused ->
        %{
          count: refused.refused_count,
          last_refused_at: refused.last_refused_at,
          room_at: SendingBudget.room_at(user_id, now)
        }
    end
  end

  @doc "Dismisses the notice for the account `user_id` until another booking is refused."
  @spec dismiss(pos_integer()) :: :ok
  def dismiss(user_id) when is_integer(user_id), do: RefusedBookingQueries.dismiss(user_id)
end
