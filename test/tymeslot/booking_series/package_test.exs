defmodule Tymeslot.BookingSeries.PackageTest do
  @moduledoc """
  Booking a package: a seat on every date the host planned, all or none,
  each as long as it was planned, confirmed once. The dates the booker
  submits must be the package's own as they stand when the booking is
  written.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :integration

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.BookingSeriesTestHelpers, only: [email_jobs: 1, host: 0]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.PackageTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.BookingSeries
  alias Tymeslot.BookingSeries.Occurrence
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.SeriesAnnouncementWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.setup_calendar_mocks()

    host = host()
    type = package_type(host)
    # Two years apart: a package has no span of its own to keep to.
    dates = [
      plan!(type, at(5)),
      plan!(type, at(12), duration_minutes: 90),
      plan!(type, at(730), duration_minutes: 30)
    ]

    %{host: host, type: type, dates: dates, starts: [at(5), at(12), at(730)]}
  end

  defp seats, do: Repo.all(from(p in ParticipantSchema, order_by: p.series_position))
  defp series_count, do: Repo.aggregate(SeriesSchema, :count)

  # Runs `change` once the booking holds the organiser's schedule lock:
  # after its dates were checked, before anything is written.
  defp once_locked(change) do
    TelemetryCapture.attach_handler([[:tymeslot, :repo, :query]], fn _event, _measures, meta ->
      if meta.query =~ "pg_advisory_xact_lock" and is_nil(Process.put(:changed_once, true)),
        do: change.()
    end)
  end

  defp move!(date, starts_at) do
    date
    |> Changeset.change(start_time: starts_at, end_time: DateTime.add(starts_at, 60, :minute))
    |> Repo.update!()
  end

  defp assert_nothing_booked do
    assert series_count() == 0
    assert seats() == []
    assert all_enqueued(worker: SeriesAnnouncementWorker) == []
  end

  describe "booking a package" do
    test "takes a seat on every date, in order, whatever order they came in", ctx do
      assert {:ok, %{series: series, meetings: meetings, participants: participants}} =
               book_package(ctx.type, Enum.reverse(ctx.starts))

      assert Enum.map(meetings, & &1.id) == Enum.map(ctx.dates, & &1.id)

      assert [%SeriesSchema{mode: :package, occurrences_count: 3} = stored] =
               Repo.all(SeriesSchema)

      assert stored.id == series.id
      assert DateTime.compare(stored.first_start_at, at(5)) == :eq
      assert {stored.frequency, stored.interval, stored.unit_price_cents} == {nil, nil, nil}

      assert Enum.map(seats(), &{&1.series_id, &1.series_position, &1.meeting_id}) ==
               ctx.dates |> Enum.with_index(1) |> Enum.map(fn {d, n} -> {series.id, n, d.id} end)

      assert Enum.map(participants, & &1.id) == Enum.map(seats(), & &1.id)
      # No date was added beside those planned.
      assert Repo.aggregate(MeetingSchema, :count) == 3
    end

    test "is confirmed once to each side, as a package with its dates", ctx do
      with_scoped_config(:tymeslot, :email_service_module, EmailService)
      assert {:ok, %{series: series}} = book_package(ctx.type, ctx.starts)

      assert :ok = perform_job(SeriesAnnouncementWorker, %{"series_id" => series.id})
      assert [_one] = email_jobs("send_series_confirmation")
      assert email_jobs("send_seat_confirmation_emails") == []
      Oban.drain_queue(queue: :emails)

      assert_received {:email, first}
      assert_received {:email, second}
      refute_received {:email, _third}

      {[attendee], [organizer]} =
        Enum.split_with([first, second], &(&1.to == [{"Ada Lovelace", "ada@example.com"}]))

      assert attendee.subject == "Your package of 3 dates with Grace Hopper is booked"
      assert organizer.subject == "Ada Lovelace booked a package of 3 dates"
      assert organizer.html_body =~ "New package booking"
      assert attendee.text_body =~ "Manage your package: "
      assert attendee.text_body =~ "/series/#{series.uid}"

      for email <- [attendee, organizer], body <- [email.text_body, email.html_body] do
        for position <- 1..3, do: assert(body =~ "Date #{position} of 3")
        refute body =~ ~r/\bsessions?\b/i
        # The word, not the path of the page managing the booking.
        refute body =~ ~r/(?<!\/)\bseries\b(?!\/|-)/i
      end
    end

    test "is previewed date by date, each as long as it was planned", ctx do
      assert {:ok, occurrences} = BookingSeries.preview(ctx.type, ctx.starts)

      assert Enum.map(occurrences, & &1.status) == [:available, :available, :available]
      assert Enum.map(occurrences, &DateTime.diff(&1.end, &1.start, :minute)) == [60, 90, 30]
      assert BookingSeries.preview(ctx.type, tl(ctx.starts)) == {:error, :package_changed}
    end
  end

  describe "a package that cannot be had whole" do
    test "is refused with the date that is full", ctx do
      [_first, second, _third] = ctx.dates
      for n <- 1..3, do: insert(:participant, meeting: second, email: "p#{n}@example.com")

      assert {:error, {:occurrences_unavailable, [%Occurrence{position: 2} = full]}} =
               book_package(ctx.type, ctx.starts)

      assert full.status == {:unavailable, :session_full}
      assert series_count() == 0
      assert length(seats()) == 3
    end

    test "is refused with the date whose registration has closed", ctx do
      [first, _second, _third] = ctx.dates
      closed = DateTime.add(DateTime.utc_now(:second), -1, :hour)
      {:ok, _closed} = PlannedSessions.set_registration_close(first, ctx.host.user.id, closed)

      assert {:error, {:occurrences_unavailable, [%Occurrence{position: 1} = gone]}} =
               book_package(ctx.type, ctx.starts)

      assert gone.status == {:unavailable, :no_session}
      assert_nothing_booked()
    end

    test "is refused to an email already booked on it", ctx do
      assert {:ok, _booked} = book_package(ctx.type, ctx.starts)

      assert {:error, {:occurrences_unavailable, taken}} = book_package(ctx.type, ctx.starts)

      assert Enum.map(taken, &{&1.position, &1.status}) ==
               for(n <- 1..3, do: {n, {:unavailable, :already_booked}})

      assert series_count() == 1
      assert length(seats()) == 3
    end
  end

  describe "dates that are no longer the ones submitted" do
    test "a date moved since the page was loaded", ctx do
      move!(hd(ctx.dates), at(6))
      assert book_package(ctx.type, ctx.starts) == {:error, :package_changed}
      assert_nothing_booked()
    end

    test "a date added since the page was loaded", ctx do
      plan!(ctx.type, at(19))
      assert book_package(ctx.type, ctx.starts) == {:error, :package_changed}
      assert_nothing_booked()
    end

    test "a date left out, or named twice", ctx do
      [first, second, _third] = ctx.starts
      assert book_package(ctx.type, [first, second]) == {:error, :package_changed}
      assert book_package(ctx.type, [first, second, second]) == {:error, :package_changed}
      assert_nothing_booked()
    end

    test "a date moved while the booking waited for the schedule lock", ctx do
      once_locked(fn -> move!(hd(ctx.dates), at(6)) end)
      assert book_package(ctx.type, ctx.starts) == {:error, :package_changed}
      assert_nothing_booked()
    end

    test "a type made bookable date by date before or during the booking", ctx do
      once_locked(fn -> make_flexible!(ctx.type) end)
      assert book_package(ctx.type, ctx.starts) == {:error, :package_changed}
      # That change was rolled back with the booking; this one stands.
      make_flexible!(ctx.type)
      assert book_package(ctx.type, ctx.starts) == {:error, :package_changed}

      ctx.type.id |> stored_type() |> Changeset.change(series_mode: nil) |> Repo.update!()
      assert book_package(ctx.type, ctx.starts) == {:error, :package_changed}
      assert_nothing_booked()
    end

    test "a package with one date left", ctx do
      [first, second, third] = ctx.dates

      for date <- [second, third],
          do: {:ok, _gone} = PlannedSessions.cancel(date, ctx.host.user.id)

      assert book_package(ctx.type, [first.start_time]) == {:error, :package_changed}
      assert_nothing_booked()
    end
  end

  test "a package is booked in no other mode", ctx do
    flexible = %{mode: :flexible, starts: Enum.take(ctx.starts, 2)}
    recurring = %{mode: :recurring, first_start: at(5), count: 3}

    assert book_series(ctx.type, flexible) == {:error, :series_not_offered}
    assert book_series(ctx.type, recurring) == {:error, :series_not_offered}
    assert_nothing_booked()
  end

  test "a paid package is refused rather than booked without its payment", ctx do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    insert(:connect_account, user: ctx.host.user, default_currency: "eur", charges_enabled: true)

    ctx.type
    |> Changeset.change(payment_required: true, price_cents: 9_000)
    |> Repo.update!()

    assert book_package(ctx.type, ctx.starts) == {:error, :payments_unavailable}
    assert_nothing_booked()
  end

  test "whether a date can be added is decided by the stored type", ctx do
    assert {:ok, _booked} = book_package(ctx.type, ctx.starts)
    held_since_before = %{ctx.type | series_mode: nil}

    assert PlannedSessions.add(held_since_before, ctx.host.user.id, at(19)) ==
             {:error, :package_booked}
  end

  defp make_flexible!(type) do
    type.id
    |> stored_type()
    |> Changeset.change(
      series_mode: :flexible,
      series_min_occurrences: 2,
      series_max_occurrences: 5
    )
    |> Repo.update!()
  end

  defp stored_type(id), do: Repo.get!(MeetingTypeSchema, id)
end
