defmodule Tymeslot.Meetings.SessionLengthChangeTest do
  @moduledoc """
  The host giving a planned session another length: what is checked, that a
  change of length alone owes everything a move does, and that everyone
  booked hears of it exactly once. The real email templates are delivered to
  the test process.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :emails
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers, only: [booked_event: 1]

  alias Tymeslot.Meetings.CalendarWriteTiming
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  @notice "send_seat_session_moved"

  setup :verify_on_exit!

  setup do
    TestMocks.setup_all_mocks()
    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)

    user = insert(:user, name: "Host")
    insert(:profile, user: user, timezone: "Etc/UTC")

    type = fixed_date_type(user, [])
    # 18:00 to 19:30.
    %{user: user, type: type, session: plan!(type, at(10, ~T[18:00:00]))}
  end

  defp fixed_date_type(user, attrs) do
    insert(
      :meeting_type,
      Keyword.merge(
        [
          user: user,
          duration_minutes: 90,
          max_participants: 10,
          fixed_dates: true,
          locations: [in_person_location([insert(:venue, user: user)])]
        ],
        attrs
      )
    )
  end

  defp at(days, time), do: Date.utc_today() |> Date.add(days) |> DateTime.new!(time, "Etc/UTC")

  defp plan!(type, starts_at) do
    {:ok, session} = PlannedSessions.add(type, type.user_id, starts_at)
    session
  end

  defp book(session, email),
    do: insert(:participant, meeting: session, email: email, timezone: "Etc/UTC")

  # The length changed as the form does: from the session as it is stored.
  defp change_length(session, minutes, starts_at \\ nil) do
    session = Repo.reload!(session)

    PlannedSessions.move(
      session,
      session.organizer_user_id,
      starts_at || session.start_time,
      session.registration_closes_at,
      duration_minutes: minutes
    )
  end

  defp notices, do: all_enqueued(worker: EmailWorker, args: %{"action" => @notice})

  defp send_notices, do: Enum.map(notices(), &perform_job(EmailWorker, &1.args))

  defp received_for(address) do
    assert_received {:email, %Swoosh.Email{to: [{_name, ^address}]} = email}
    email
  end

  defp ics(%Swoosh.Email{attachments: attachments}) do
    assert [%{data: data}] = Enum.filter(attachments, &(&1.content_type =~ "text/calendar"))
    data
  end

  defp basic(datetime), do: Calendar.strftime(datetime, "%Y%m%dT%H%M%SZ")

  describe "a date nobody is booked on" do
    for {minutes, ends} <- [{120, ~T[20:00:00]}, {45, ~T[18:45:00]}] do
      test "takes a length of #{minutes} minutes, and tells nobody", ctx do
        assert {:ok, changed} = change_length(ctx.session, unquote(minutes))

        stored = Repo.reload!(changed)
        assert stored.start_time == ctx.session.start_time
        assert stored.end_time == at(10, unquote(Macro.escape(ends)))
        assert stored.duration == unquote(minutes)

        assert_enqueued(
          worker: CalendarEventWorker,
          args: %{"action" => "update", "meeting_id" => stored.id}
        )

        assert notices() == []
      end
    end
  end

  describe "the length" do
    test "is held to the lengths a new date takes", ctx do
      for minutes <- [0, 4, 47, 1445, -30] do
        assert {minutes, change_length(ctx.session, minutes)} ==
                 {minutes, {:error, :invalid_duration}}
      end

      assert Repo.reload!(ctx.session).end_time == ctx.session.end_time
    end

    test "may be the type's own, even one saved off the usual step", ctx do
      type = fixed_date_type(ctx.user, duration_minutes: 47)

      {:ok, session} =
        PlannedSessions.add(type, ctx.user.id, at(5, ~T[10:00:00]), duration_minutes: 60)

      assert {:ok, %{duration: 47}} = change_length(session, 47)
    end

    test "must leave the host's other bookings free", ctx do
      plan!(ctx.type, at(10, ~T[20:00:00]))

      assert {:error, :time_conflict} = change_length(ctx.session, 180)
      assert Repo.reload!(ctx.session).end_time == at(10, ~T[19:30:00])

      assert {:ok, _shorter} = change_length(ctx.session, 60)
    end
  end

  describe "a date people are booked on" do
    test "each participant and guest gets one email with the new end", ctx do
      ada = book(ctx.session, "ada@example.com")
      book(ctx.session, "grace@example.com")

      {:ok, [guest]} =
        Guests.create_for_participant(ctx.session.id, ada.id, ["charles@example.com"])

      {:ok, _invited} = GuestQueries.mark_confirmation_sent(guest, DateTime.utc_now(:second))
      {:ok, _accepted} = Guests.record_rsvp(guest.rsvp_token, :accepted)

      assert {:ok, _longer} = change_length(ctx.session, 120)
      assert send_notices() == [:ok, :ok]

      participant = received_for("ada@example.com")
      assert participant.subject =~ "New end time"
      assert participant.text_body =~ "now ends at 08:00 PM UTC instead of 07:30 PM UTC"
      refute participant.text_body =~ "WILL YOU BE THERE"
      assert ics(participant) =~ "DTEND:#{basic(at(10, ~T[20:00:00]))}"
      assert ics(participant) =~ "SEQUENCE:#{ada.ical_sequence + 1}"

      assert received_for("grace@example.com").subject =~ "New end time"

      # The guest's answer was to the old length, so they are asked again.
      assert {:ok, %{status: :pending}} = GuestQueries.get_by_token(guest.rsvp_token)
      asked = received_for("charles@example.com")
      assert asked.text_body =~ "now ends at 08:00 PM UTC instead of 07:30 PM UTC"
      assert asked.text_body =~ "WILL YOU BE THERE AT THE NEW TIME?"
      assert asked.html_body =~ guest.rsvp_token
      refute asked.text_body =~ "your answer stands"

      refute_received {:email, _another}
    end

    test "a new start and length at once is one email, of the new time", ctx do
      book(ctx.session, "ada@example.com")

      assert {:ok, moved} = change_length(ctx.session, 30, at(12, ~T[09:00:00]))
      assert moved.end_time == at(12, ~T[09:30:00])
      assert send_notices() == [:ok]

      email = received_for("ada@example.com")
      assert email.subject =~ "Meeting Rescheduled"
      assert ics(email) =~ "DTEND:#{basic(at(12, ~T[09:30:00]))}"
      refute_received {:email, _another}
    end

    test "a length changed and changed back tells nobody", ctx do
      book(ctx.session, "ada@example.com")

      assert {:ok, _longer} = change_length(ctx.session, 120)
      assert {:ok, _as_it_was} = change_length(ctx.session, 90)

      assert send_notices() == [:ok]
      refute_received {:email, _any}
    end

    test "two changes before the notice goes out are one email, from the first length", ctx do
      book(ctx.session, "ada@example.com")

      assert {:ok, _longer} = change_length(ctx.session, 120)
      assert {:ok, _longest} = change_length(ctx.session, 150)

      assert send_notices() == [:ok]

      assert received_for("ada@example.com").text_body =~
               "now ends at 08:30 PM UTC instead of 07:30 PM UTC"

      refute_received {:email, _another}
    end

    # The end the host dragged in their calendar is announced after a delay;
    # the length set here overtakes it.
    test "a waiting notice of an end changed in the host's calendar is not sent too", ctx do
      book(ctx.session, "ada@example.com")

      :ok = ExternalCalendar.apply_external_end_change(ctx.session, at(10, ~T[20:00:00]))
      assert {:ok, _longest} = change_length(ctx.session, 150)

      assert send_notices() == [:ok]

      assert [waiting] =
               all_enqueued(worker: EmailWorker, args: %{"action" => "send_end_change_emails"})

      assert {:discard, _nothing_to_tell} = perform_job(EmailWorker, waiting.args)

      assert received_for("ada@example.com").text_body =~
               "now ends at 08:30 PM UTC instead of 07:30 PM UTC"

      refute_received {:email, _another}
    end

    test "a seat being paid for is released", ctx do
      held = insert(:seat_hold, meeting: ctx.session, email: "paying@example.com")

      assert {:ok, _longer} = change_length(ctx.session, 120)
      assert %{status: :released, released_reason: :session_moved} = SeatHolds.get(held.id)
    end
  end

  test "a date of a booked package can take another length, and keeps its seats", ctx do
    package = fixed_date_type(ctx.user, series_mode: :package)
    first = plan!(package, at(5, ~T[10:00:00]))
    second = plan!(package, at(7, ~T[10:00:00]))
    seats = Enum.map([first, second], &book(&1, "ada@example.com"))
    assert PlannedSessions.cancel(second, ctx.user.id) == {:error, :package_booked}

    assert {:ok, _shorter} = change_length(second, 30)
    assert Enum.map(seats, &Repo.reload!(&1).cancelled_at) == [nil, nil]

    assert send_notices() == [:ok]
    assert received_for("ada@example.com").subject =~ "New end time"
    refute_received {:email, _another}
  end

  # The calendar write may wait for its server; the event it then finds, at
  # the session's old time, is one nobody touched.
  test "a calendar write that waited does not take the old time for a move by the host", ctx do
    before = booked_event(%{ctx.session | provider_event_id: "event-1"})

    changes = [{120, nil}, {120, at(12, ~T[09:00:00])}, {30, at(13, ~T[09:00:00])}, {60, nil}]

    for {minutes, starts_at} <- changes do
      {:ok, changed} = change_length(ctx.session, minutes, starts_at)
      changed = Repo.reload!(changed)
      event_data = Map.take(changed, [:start_time, :end_time])

      assert {:ok, ^event_data, :booked} =
               CalendarWriteTiming.settle_read(changed, event_data, {:ok, [before]})
    end
  end
end
