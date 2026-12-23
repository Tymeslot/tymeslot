defmodule Tymeslot.BookingSeries.PackageCancelTest do
  @moduledoc """
  A booked package is given up whole: its booker cancels every date still to
  come at once, and can neither cancel nor move a single one, so nothing
  they are sent about one date offers to. The dates themselves stand, and
  are the host's to change again once nobody is booked.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :integration

  import Mox

  import Tymeslot.BookingSeriesTestHelpers,
    only: [email_jobs: 1, host: 0, move_to: 1, reload_series: 1]

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.PackageTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.CancelSeat
  alias Tymeslot.Bookings.RescheduleSeat
  alias Tymeslot.BookingSeries
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.MeetingLinks
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.Recipient
  alias Tymeslot.Repo
  alias Tymeslot.Scheduling.ThemeFlow
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.setup_calendar_mocks()

    host = host()
    type = package_type(host)
    dates = [plan!(type, at(5)), plan!(type, at(12)), plan!(type, at(19))]
    {:ok, booked} = book_package(type, [at(5), at(12), at(19)])

    %{
      host: host,
      type: type,
      dates: dates,
      series: booked.series,
      seats: booked.participants,
      page: MeetingLinks.series_url(booked.series, host.profile)
    }
  end

  # The booker's and the host's copies of the emails the test caused.
  defp sent_pair do
    assert_received {:email, first}
    assert_received {:email, second}
    refute_received {:email, _third}

    {[attendee], [organizer]} =
      Enum.split_with([first, second], &(&1.to == [{"Ada Lovelace", "ada@example.com"}]))

    {attendee, organizer}
  end

  defp live?(seat), do: ParticipantSchema.live?(Repo.reload!(seat))

  # A type whose sessions are picked one by one, booked by Ada for two.
  defp flexible_seats(host) do
    type =
      package_type(host,
        name: "Open studio",
        fixed_dates: false,
        series_mode: :flexible,
        series_min_occurrences: 2,
        series_max_occurrences: 5
      )

    {:ok, %{series: series, participants: seats}} =
      book_series(type, %{mode: :flexible, starts: [at(6), at(13)]})

    {series, seats}
  end

  describe "cancelling the remaining dates" do
    test "gives up every seat, leaves the dates standing and unlocks them", ctx do
      [first | _rest] = ctx.dates
      assert PlannedSessions.cancel(first, ctx.host.user.id) == {:error, :package_booked}

      assert {:ok, %{cancelled: [_s1, _s2, _s3], refund: :none}} =
               BookingSeries.cancel_remaining(ctx.series, caller: :attendee)

      assert Enum.filter(ctx.seats, &live?/1) == []
      assert %DateTime{} = reload_series(ctx.series).cancelled_at

      assert Enum.map(PackageDates.sessions(ctx.type), &{&1.id, &1.status}) ==
               Enum.map(ctx.dates, &{&1.id, :confirmed})

      refute PackageDates.booked?(ctx.type)
      assert {:ok, _fourth} = PlannedSessions.add(ctx.type, ctx.host.user.id, at(26))
      assert {:ok, %{status: :cancelled}} = PlannedSessions.cancel(first, ctx.host.user.id)
    end

    test "tells each side once, about the dates of a package", ctx do
      with_scoped_config(:tymeslot, :email_service_module, EmailService)
      assert {:ok, _done} = BookingSeries.cancel_remaining(ctx.series, caller: :attendee)

      assert [%Oban.Job{args: args}] = email_jobs("send_series_cancellation")
      assert email_jobs("send_seat_cancellation_emails") == []
      assert :ok = perform_job(EmailWorker, args)
      {attendee, organizer} = sent_pair()

      assert attendee.subject == "3 dates of your package cancelled"
      assert organizer.subject == "Ada Lovelace cancelled 3 dates of their package"

      for email <- [attendee, organizer], body <- [email.text_body, email.html_body] do
        assert body =~ "Date 3 of 3"
        refute body =~ ~r/\bsessions?\b/i
      end
    end

    test "is worded for the host who does it", ctx do
      with_scoped_config(:tymeslot, :email_service_module, EmailService)

      assert {:ok, _done} =
               BookingSeries.cancel_remaining(ctx.series,
                 caller: :organizer,
                 acting_user: ctx.host.user
               )

      [%Oban.Job{args: args}] = email_jobs("send_series_cancellation")
      assert :ok = perform_job(EmailWorker, args)
      {attendee, organizer} = sent_pair()

      assert attendee.text_body =~ "I've had to cancel your package"
      assert organizer.subject == "You cancelled 3 dates of the package Ada Lovelace booked"
    end

    test "leaves a date already held as it was, and another booker's seats", ctx do
      {:ok, %{participants: others}} =
        book_package(ctx.type, [at(5), at(12), at(19)], %{
          "name" => "Bob",
          "email" => "bob@example.com"
        })

      [first | _rest] = ctx.dates
      yesterday = at(-1)

      first
      |> Changeset.change(start_time: yesterday, end_time: DateTime.add(yesterday, 1, :hour))
      |> Repo.update!()

      assert {:ok, %{cancelled: [_s2, _s3]}} =
               BookingSeries.cancel_remaining(ctx.series, caller: :attendee)

      assert Enum.map(ctx.seats, &live?/1) == [true, false, false]
      assert Enum.reject(others, &live?/1) == []
    end
  end

  describe "a single date" do
    test "can be neither cancelled nor moved by its booker", ctx do
      [seat | _rest] = ctx.seats
      token = seat.management_token
      refused = {:error, :part_of_package}

      assert CancelSeat.execute(token) == refused
      assert RescheduleSeat.execute(token, move_to(12), ctx.host.user.id) == refused
      assert Meetings.fetch_cancellable_seat(token) == refused
      assert ThemeFlow.seat_move_context(token, ctx.host.user.id) == refused

      assert Enum.reject(ctx.seats, &live?/1) == []
      assert Repo.reload!(seat).meeting_id == hd(ctx.dates).id
    end

    test "of any other group series still can", ctx do
      {_series, [first, second]} = flexible_seats(ctx.host)

      assert {:ok, _context} =
               ThemeFlow.seat_move_context(first.management_token, ctx.host.user.id)

      assert {:ok, _seat} = Meetings.fetch_cancellable_seat(first.management_token)

      assert {:ok, %{meeting: moved}} =
               RescheduleSeat.execute(first.management_token, move_to(8), ctx.host.user.id)

      assert moved.start_time == at(8)
      assert {:ok, _outcome} = CancelSeat.execute(second.management_token)
      refute live?(second)
    end

    test "names the page of its package, another series' seat none", ctx do
      {_series, [other | _rest]} = flexible_seats(ctx.host)
      [seat | _rest] = ctx.seats

      assert Meetings.seat_package_path(seat.management_token) ==
               {:ok, "/#{ctx.host.profile.username}/series/#{ctx.series.uid}"}

      assert Meetings.seat_package_path(other.management_token) == {:error, :not_found}
      assert Meetings.seat_package_path("unknown") == {:error, :not_found}
    end
  end

  describe "links" do
    test "the page of a package has none for a date, that of another series does", ctx do
      {flexible, _seats} = flexible_seats(ctx.host)

      overview = BookingSeries.attendee_overview(ctx.series, ctx.host.profile)

      assert Enum.map(overview.sessions, &{&1.status, &1.links}) ==
               List.duplicate({:upcoming, nil}, 3)

      assert overview.upcoming == 3

      other = BookingSeries.attendee_overview(flexible, ctx.host.profile)
      assert [%{links: %{cancel_url: url}}, _second] = other.sessions
      assert url =~ ~r"/seat/.+/cancel$"
    end

    test "the meeting as a package's booker sees it has none", ctx do
      [date | _rest] = ctx.dates
      seen = Recipient.meeting_as_seen_by(date, Repo.reload!(hd(ctx.seats)))

      assert seen.attendee_email == "ada@example.com"
      assert {seen.cancel_url, seen.reschedule_url} == {nil, nil}
    end

    test "a date's reminder leads to the page of the whole package", ctx do
      with_scoped_config(:tymeslot, :email_service_module, EmailService)
      [seat | _rest] = ctx.seats

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_seat_reminder",
                 "meeting_id" => seat.meeting_id,
                 "participant_id" => seat.id,
                 "reminder_value" => 1,
                 "reminder_unit" => "hours",
                 "relevant_until" => DateTime.to_iso8601(at(5))
               })

      assert_received {:email, email}
      assert_leads_to_package(email, ctx)
    end

    test "the notice of a date the host moved does too", ctx do
      with_scoped_config(:tymeslot, :email_service_module, EmailService)
      [first | _rest] = ctx.dates
      assert {:ok, _moved} = PlannedSessions.move(first, ctx.host.user.id, at(6), nil)

      Oban.drain_queue(queue: :emails, with_scheduled: DateTime.add(DateTime.utc_now(), 1, :hour))
      assert_received {:email, %{to: [{"Ada Lovelace", "ada@example.com"}]} = email}
      assert_leads_to_package(email, ctx)
    end

    test "the notice of a date lost does too, rather than asking for a new booking", ctx do
      with_scoped_config(:tymeslot, :email_service_module, EmailService)
      # The host deleted its event in their own calendar.
      assert {:ok, _cancelled} = ctx.dates |> hd() |> Cancel.execute_external()

      Oban.drain_queue(queue: :emails, with_recursion: true)

      assert_received {:email,
                       %{
                         to: [{"Ada Lovelace", "ada@example.com"}],
                         subject: "Meeting Cancelled" <> _date
                       } = email}

      assert_leads_to_package(email, ctx)

      for body <- [email.text_body, email.html_body] do
        assert body =~ "This was one date of your package."
        refute body =~ "schedule a new appointment"
        refute body =~ "available for booking again"
      end
    end
  end

  defp assert_leads_to_package(email, ctx) do
    assert email.text_body =~ "Manage your package: #{ctx.page}"
    assert email.html_body =~ ctx.page
    assert email.html_body =~ "Manage your package"

    for body <- [email.text_body, email.html_body] do
      refute body =~ ~r"/seat/[^/]+/(cancel|reschedule)"
    end
  end
end
