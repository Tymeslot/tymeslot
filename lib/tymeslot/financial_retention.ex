defmodule Tymeslot.FinancialRetention do
  @moduledoc """
  Single entry point for purging a host's identifying data while retaining
  the financial records that commercial law requires us to keep, and for
  deleting those records once that period has ended.

  Core's records are booking payments and Connect accounts
  (`Tymeslot.MeetingPayments.DataRetention`). A deployment that keeps
  financial records of its own adds a `Tymeslot.FinancialRetention.Provider`
  under `:financial_retention_providers`. This module runs all of them in one
  transaction, so a host is never left half-anonymised.

  Inside that transaction `anonymise_host/1` calls each provider and runs two
  writes of its own:

    * `BookingPaymentQueries.anonymise_for_host/2` — scrubs attendee PII
      (`attendee_email`, `attendee_name`, `meeting_type_name`,
      `booking_theme_id`) on every booking_payment for the host while
      retaining the host snapshot fields (`host_email`, `host_name`,
      `host_user_id`).
    * `ConnectAccountQueries.soft_delete_for_user/2` — marks the host's
      Stripe Connect account row as `deleted`, nilifies `user_id`, and
      records `deleted_at`. It also schedules the revocation of Tymeslot's
      access to that Stripe account
      (`ConnectAccountRetirement.schedule_revocation/1`), in the same
      transaction.

  Required for tax-record retention under EU and Swiss commercial law
  (GDPR Art. 17(3)(b) carve-out for legal-obligation retention).

  ## End of the retention period

  That carve-out lasts only as long as the obligation. `purge_expired/1`
  applies its end, and `Tymeslot.Workers.DataRetentionWorker` runs it daily.

  The period is `financial_record_years` (default 10) under
  `config :tymeslot, :payments, retention: [...]`. Commercial law generally
  counts it from the end of the financial year a record belongs to, not from
  the record's own date, so a record from 3 January and one from 30 December
  of the same year expire on the same day. `financial_year_start_month`
  (default 1, the calendar year) sets where that year begins.

  A record is dated by its own financial event, not by when its host was
  deleted: a booking payment by `paid_at` (or `inserted_at` if never paid).
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Clock
  alias Tymeslot.MeetingPayments.DataRetention, as: MeetingPaymentsRetention
  alias Tymeslot.Repo

  @retention Application.compile_env(:tymeslot, :payments, [])[:retention] || []
  @financial_record_years Keyword.get(@retention, :financial_record_years, 10)
  @financial_year_start_month Keyword.get(@retention, :financial_year_start_month, 1)

  unless is_integer(@financial_record_years) and @financial_record_years > 0 do
    raise ArgumentError,
          "financial_record_years must be a positive integer, got: " <>
            inspect(@financial_record_years)
  end

  unless @financial_year_start_month in 1..12 do
    raise ArgumentError,
          "financial_year_start_month must be 1..12, got: " <>
            inspect(@financial_year_start_month)
  end

  @typedoc "Core's counts, merged with those of each provider."
  @type purge_counts :: %{
          required(:booking_payments_deleted) => non_neg_integer(),
          required(:booking_payment_attendees_scrubbed) => non_neg_integer(),
          optional(atom()) => non_neg_integer()
        }

  @spec anonymise_host(integer()) :: :ok | {:error, term()}
  def anonymise_host(user_id) when is_integer(user_id) do
    now = DateTime.utc_now(:second)

    result =
      Repo.transaction(fn ->
        :ok = MeetingPaymentsRetention.anonymise_host(user_id, now)
        Enum.each(providers(), fn provider -> :ok = provider.anonymise_host(user_id, now) end)
      end)

    case result do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Applies the end of the statutory retention period to every financial record
  dated before `retention_cutoff/1` for `now`'s date.

    * Deleted hosts' booking payments are deleted, and whatever each provider
      keeps for them.
    * Booking payments of hosts who still exist keep their row, but lose the
      attendee's name and email.

  Returns how many rows each step touched.
  """
  @spec purge_expired(DateTime.t()) :: {:ok, purge_counts()} | {:error, term()}
  def purge_expired(now \\ Clock.utc_now()) do
    cutoff = retention_cutoff(DateTime.to_date(now))
    updated_at = DateTime.truncate(now, :second)

    Repo.transaction(fn ->
      Enum.reduce(
        providers(),
        MeetingPaymentsRetention.purge_before(cutoff, updated_at),
        &Map.merge(&2, &1.purge_before(cutoff))
      )
    end)
  end

  defp providers, do: AppEnv.get_env(:tymeslot, :financial_retention_providers, [])

  @doc """
  The instant before which a financial record's retention period has ended on
  `today`: the start of the most recent financial year that began at least
  `years` years ago. A record dated before it belongs to a financial year that
  closed `years` or more years ago.

  With the defaults (ten years, calendar financial year), a record from 2026
  is kept until its year has closed ten years ago: on 31 December 2036 the
  cutoff is 1 January 2026, so it is kept, and from 1 January 2037 the cutoff
  is 1 January 2027, so it is past its period.
  """
  @spec retention_cutoff(Date.t(), pos_integer(), 1..12) :: DateTime.t()
  def retention_cutoff(
        %Date{} = today,
        years \\ @financial_record_years,
        start_month \\ @financial_year_start_month
      ) do
    reference = Date.shift(today, year: -years)
    year_start = Date.new!(reference.year, start_month, 1)

    year_start =
      if Date.after?(year_start, reference),
        do: Date.shift(year_start, year: -1),
        else: year_start

    DateTime.new!(year_start, ~T[00:00:00], "Etc/UTC")
  end
end
