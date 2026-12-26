defmodule Tymeslot.Polls.PollFlowIntegrationTest do
  @moduledoc """
  End-to-end journey for meeting polls, exercising the real internal stack and
  stubbing only the external calendar boundary.

  The happy path drives the link request and voting through the public voting
  LiveView (`/:username/poll/:token`) to prove the web wiring, following the
  personal link out of the email it arrives in, then confirms a winning slot
  through `Polls.Confirm`. The remaining scenarios (vote editing,
  closed-poll rejection, the confirmation race, and the slot/participant caps)
  drive the domain directly where a full LiveView round-trip would add nothing.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :polls

  use Oban.Testing, repo: Tymeslot.Repo

  import Ecto.Query
  import Tymeslot.Factory
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]

  alias Ecto.Changeset
  alias Phoenix.ConnTest
  alias Tymeslot.Availability.TimeOff
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Meetings.Cancellation
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Polls
  alias Tymeslot.Polls.Confirm
  alias Tymeslot.Polls.PollParticipantSchema
  alias Tymeslot.Polls.PollSchema
  alias Tymeslot.Polls.PollVoteSchema
  alias Tymeslot.Polls.Voting
  alias Tymeslot.Repo
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  setup do
    # Confirmation runs through the ad-hoc booking path, which checks the host's
    # calendar for conflicts — stub that external boundary for the whole module.
    TestMocks.setup_calendar_mocks()
    TestMocks.resolve_booking_calendars()
    :ok
  end

  defp poll_path(username, token), do: "/#{username}/poll/#{token}"

  # Asks for a voting link on the public page, follows the link out of the
  # email it arrives in, and casts the votes through it, each on a fresh
  # connection. Returns the voting view.
  defp vote_via_liveview(username, token, %{name: name, email: email}, votes) do
    {:ok, view, _html} = live(ConnTest.build_conn(), poll_path(username, token))

    html =
      view
      |> form("form[data-testid='poll-register-form']", %{"name" => name, "email" => email})
      |> render_submit()

    # The page never hands out the personal link; only the email does.
    refute html =~ "?p="
    assert has_element?(view, "[data-testid='poll-link-sent']")

    {:ok, view, _html} = live(ConnTest.build_conn(), emailed_link(email))

    view
    |> form("form[data-testid='poll-vote-form']", %{"votes" => votes})
    |> render_submit()

    view
  end

  # Delivers the queued link email to `email` and returns the path of the
  # personal link in it.
  defp emailed_link(email) do
    participant = Repo.get_by!(PollParticipantSchema, email: email)

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_poll_participant_link",
               "participant_id" => participant.id
             })

    assert_received {:email, %{to: [{_name, ^email}], text_body: text_body}}
    [link] = Regex.run(~r{https?://\S+\?p=[\w-]+}, text_body)
    uri = URI.parse(link)
    "#{uri.path}?#{uri.query}"
  end

  # Asks for a link and returns the participant it created, as following the
  # emailed link would resolve them.
  defp request(poll, attrs) do
    assert {:ok, _outcome} = Voting.request_link(poll, attrs)
    Repo.get_by!(PollParticipantSchema, poll_id: poll.id, email: attrs.email)
  end

  defp vote_count(poll_id) do
    Repo.aggregate(
      from(v in PollVoteSchema,
        join: p in PollParticipantSchema,
        on: v.poll_participant_id == p.id,
        where: p.poll_id == ^poll_id
      ),
      :count
    )
  end

  describe "full happy path" do
    test "two participants vote through the page and the host confirms a meeting", %{conn: conn} do
      %{user: user, profile: profile} = seed_booking_account("1", "journey-host", "Etc/UTC")

      # Confirmation books onto the host's primary calendar, so promote the
      # seeded integration — that is what drives the calendar-event job below.
      integration = Repo.get_by!(CalendarIntegrationSchema, user_id: user.id)

      profile
      |> Changeset.change(primary_calendar_integration_id: integration.id)
      |> Repo.update!()

      base = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)
      deadline = DateTime.add(base, 1, :day)

      slots =
        for offset <- 0..2 do
          start_time = DateTime.add(base, offset, :hour)
          %{start_time: start_time, end_time: DateTime.add(start_time, 30, :minute)}
        end

      {:ok, poll} =
        Polls.create_poll(user.id, %{
          title: "Team offsite",
          duration_minutes: 30,
          timezone: "Etc/UTC",
          deadline_at: deadline,
          slots: slots
        })

      [slot1, slot2, slot3] = poll.time_slots

      # Shared only by its link, the poll has nobody to remind: whoever
      # counts has voted. The host's deadline nudge is scheduled.
      refute_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_poll_deadline_reminders", "poll_id" => poll.id}
      )

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_poll_host_nudge",
          "poll_id" => poll.id,
          "variant" => "deadline_passed"
        }
      )

      # The host's poll page is reachable and renders the voting shell.
      {:ok, _view, html} = live(conn, poll_path(profile.username, poll.token))
      assert html =~ "poll-voting"
      assert html =~ "Team offsite"

      # Participant one registers and votes through the public page.
      vote_via_liveview(profile.username, poll.token, %{name: "Ada", email: "ada@example.com"}, %{
        slot1.id => "yes",
        slot2.id => "if_need_be",
        slot3.id => "no"
      })

      alice = Repo.get_by!(PollParticipantSchema, poll_id: poll.id, email: "ada@example.com")
      assert %DateTime{} = alice.voted_at

      # A second participant, on a fresh connection, already sees participant
      # one's tally before casting anything — the tallies are public.
      {:ok, bob_view, _html} =
        live(ConnTest.build_conn(), poll_path(profile.username, poll.token))

      assert has_element?(bob_view, "span.poll-tally--yes .poll-tally-count", "1")

      vote_via_liveview(profile.username, poll.token, %{name: "Bob", email: "bob@example.com"}, %{
        slot1.id => "yes",
        slot2.id => "yes",
        slot3.id => "no"
      })

      bob = Repo.get_by!(PollParticipantSchema, poll_id: poll.id, email: "bob@example.com")
      assert %DateTime{} = bob.voted_at

      # Votes persisted and tallies reflect both voters on the winning slot.
      {:ok, reloaded} = Polls.get_poll_for_voting(poll.token)
      tallies = Polls.tallies(reloaded)
      assert tallies[slot1.id].yes == 2
      assert tallies[slot2.id].yes == 1
      assert tallies[slot2.id].if_need_be == 1
      assert tallies[slot3.id].no == 2

      # The host confirms the winning slot.
      assert {:ok, meeting} = Confirm.confirm(poll.id, slot1.id, user.id)

      # The meeting carries the right timing and the first available voter in
      # its attendee fields, which a calendar entry needs.
      assert meeting.start_time == slot1.start_time
      assert meeting.end_time == slot1.end_time
      assert meeting.organizer_user_id == user.id
      assert meeting.attendee_email == "ada@example.com"

      # Everyone who answered is a guest, Ada included: the host manages the
      # meeting, so nobody holds a booking to move or cancel for the rest.
      assert meeting.managed_by_host

      assert meeting.id |> Guests.list_for_meeting() |> Enum.map(& &1.email) |> Enum.sort() ==
               ["ada@example.com", "bob@example.com"]

      # The calendar-event job is enqueued for the newly minted meeting.
      assert_enqueued(
        worker: CalendarEventWorker,
        args: %{"action" => "create", "meeting_id" => meeting.id}
      )

      # The poll flips to confirmed and points at the meeting.
      {:ok, confirmed} = Polls.get_poll_for_host(poll.id, user.id)
      assert confirmed.status == :confirmed
      assert confirmed.confirmed_meeting_id == meeting.id

      # Confirmation cancels the pending deadline jobs.
      refute_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_poll_deadline_reminders", "poll_id" => poll.id}
      )

      refute_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_poll_host_nudge",
          "poll_id" => poll.id,
          "variant" => "deadline_passed"
        }
      )
    end
  end

  describe "a vote whose emails cannot be queued" do
    test "is reported on the page, and saving again saves it and queues one receipt", %{
      conn: conn
    } do
      %{user: user, profile: profile} = seed_booking_account("1", "refused-vote-host", "Etc/UTC")
      poll = insert(:poll, user: user)
      slot = insert(:poll_time_slot, poll: poll)
      voter = insert(:poll_participant, poll: poll)

      {:ok, view, _html} =
        live(conn, "#{poll_path(profile.username, poll.token)}?p=#{voter.token}")

      vote =
        form(view, "form[data-testid='poll-vote-form']", %{"votes" => %{slot.id => "yes"}})

      JobRefusal.with_refused_inserts(
        JobRefusal.action("send_poll_vote_receipt"),
        :queue_not_available,
        fn -> render_submit(vote) end
      )

      assert render(view) =~ "Something went wrong on this page. Please try again."
      assert has_element?(view, "form[data-testid='poll-vote-form']")
      assert vote_count(poll.id) == 0

      render_submit(vote)

      assert vote_count(poll.id) == 1

      assert [_receipt] =
               all_enqueued(worker: EmailWorker, args: %{"action" => "send_poll_vote_receipt"})
    end
  end

  describe "vote editing" do
    test "re-casting a response replaces the prior vote rather than duplicating it" do
      %{user: user} = seed_booking_account("1", "edit-host", "Etc/UTC")
      poll = insert(:poll, user: user, status: :open)
      slot = insert(:poll_time_slot, poll: poll)

      {:ok, loaded} = Polls.get_poll_for_voting(poll.token)

      participant = request(loaded, %{name: "Cy", email: "cy@example.com"})

      assert {:ok, _yes_vote} = Voting.cast_votes(loaded, participant.token, %{slot.id => "yes"})

      {:ok, after_yes} = Polls.get_poll_for_voting(poll.token)
      assert Polls.tallies(after_yes)[slot.id].yes == 1
      assert vote_count(poll.id) == 1

      assert {:ok, _no_vote} = Voting.cast_votes(loaded, participant.token, %{slot.id => "no"})

      {:ok, after_no} = Polls.get_poll_for_voting(poll.token)
      # A single row still, now flipped to "no".
      assert vote_count(poll.id) == 1
      assert Polls.tallies(after_no)[slot.id].yes == 0
      assert Polls.tallies(after_no)[slot.id].no == 1
    end
  end

  describe "closed poll rejects voting" do
    test "a confirmed poll renders the scheduled state and refuses further votes", %{conn: conn} do
      %{user: user, profile: profile} = seed_booking_account("1", "closed-host", "Etc/UTC")

      start_time = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)
      poll = insert(:poll, user: user, status: :open)

      slot =
        insert(:poll_time_slot,
          poll: poll,
          start_time: start_time,
          end_time: DateTime.add(start_time, 30, :minute)
        )

      {:ok, loaded} = Polls.get_poll_for_voting(poll.token)

      participant = request(loaded, %{name: "Di", email: "di@example.com"})

      assert {:ok, _vote} = Voting.cast_votes(loaded, participant.token, %{slot.id => "yes"})

      assert {:ok, _confirmed} = Confirm.confirm(poll.id, slot.id, user.id)

      # Voting is now closed: a further cast is rejected and nothing changes.
      {:ok, closed} = Polls.get_poll_for_voting(poll.token)

      assert {:error, :voting_closed} =
               Voting.cast_votes(closed, participant.token, %{slot.id => "no"})

      assert vote_count(poll.id) == 1
      assert Polls.tallies(closed)[slot.id].yes == 1

      # The public page shows the confirmed / scheduled state.
      {:ok, _view, html} = live(conn, poll_path(profile.username, poll.token))
      assert html =~ "poll-confirmed"
      assert html =~ "Scheduled for"
    end
  end

  describe "a poll whose meeting the host cancelled" do
    test "no longer shows the cancelled time as scheduled", %{conn: conn} do
      %{user: user, profile: profile} =
        seed_booking_account("1", "cancelled-meeting-host", "Etc/UTC")

      start_time = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)
      poll = insert(:poll, user: user, status: :open)

      slot =
        insert(:poll_time_slot,
          poll: poll,
          start_time: start_time,
          end_time: DateTime.add(start_time, 30, :minute)
        )

      {:ok, loaded} = Polls.get_poll_for_voting(poll.token)
      participant = request(loaded, %{name: "Di", email: "di@example.com"})
      assert {:ok, _vote} = Voting.cast_votes(loaded, participant.token, %{slot.id => "yes"})
      assert {:ok, meeting} = Confirm.confirm(poll.id, slot.id, user.id)
      assert {:ok, _cancelled} = Cancellation.cancel(meeting, user.id, :none)

      {:ok, view, _html} = live(conn, poll_path(profile.username, poll.token))
      assert has_element?(view, "[data-testid='poll-meeting-cancelled']")
      refute has_element?(view, "[data-testid='poll-confirmed']")
    end
  end

  describe "confirmation race" do
    test "a slot taken since voting opened fails with :slot_taken and keeps the poll open" do
      %{user: user} = seed_booking_account("1", "race-host", "Etc/UTC")

      start_time = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)
      end_time = DateTime.add(start_time, 30, :minute)

      poll = insert(:poll, user: user, status: :open)
      slot = insert(:poll_time_slot, poll: poll, start_time: start_time, end_time: end_time)

      {:ok, loaded} = Polls.get_poll_for_voting(poll.token)

      participant = request(loaded, %{name: "Eve", email: "eve@example.com"})

      assert {:ok, _vote} = Voting.cast_votes(loaded, participant.token, %{slot.id => "yes"})

      # The host's calendar already holds a confirmed meeting at the winning slot.
      insert(:meeting,
        organizer_user_id: user.id,
        status: :confirmed,
        start_time: start_time,
        end_time: end_time
      )

      assert {:error, :slot_taken} = Confirm.confirm(poll.id, slot.id, user.id)

      {:ok, still_open} = Polls.get_poll_for_host(poll.id, user.id)
      assert still_open.status == :open
      assert still_open.confirmed_meeting_id == nil
    end
  end

  describe "time off entered after the poll went out" do
    test "stops the host confirming into it, and the poll stays open for another time" do
      %{user: user, profile: profile} = seed_booking_account("1", "away-host", "Etc/UTC")

      start_time = DateTime.utc_now() |> DateTime.add(3, :day) |> DateTime.truncate(:second)
      end_time = DateTime.add(start_time, 30, :minute)
      later_start = DateTime.add(start_time, 2, :day)

      poll = insert(:poll, user: user, status: :open)
      away_slot = insert(:poll_time_slot, poll: poll, start_time: start_time, end_time: end_time)

      other_slot =
        insert(:poll_time_slot,
          poll: poll,
          start_time: later_start,
          end_time: DateTime.add(later_start, 30, :minute)
        )

      {:ok, loaded} = Polls.get_poll_for_voting(poll.token)

      participant = request(loaded, %{name: "Eve", email: "eve@example.com"})

      assert {:ok, _vote} =
               Voting.cast_votes(loaded, participant.token, %{
                 away_slot.id => "yes",
                 other_slot.id => "yes"
               })

      # Votes are in; only now does the host book the winning day off.
      away_day = DateTime.to_date(start_time)
      {:ok, _period} = TimeOff.create(profile.id, %{starts_on: away_day, ends_on: away_day})

      assert {:error, :time_off} = Confirm.confirm(poll.id, away_slot.id, user.id)

      {:ok, still_open} = Polls.get_poll_for_host(poll.id, user.id)
      assert still_open.status == :open

      assert {:ok, meeting} = Confirm.confirm(poll.id, other_slot.id, user.id)
      assert DateTime.compare(meeting.start_time, later_start) == :eq
    end
  end

  describe "caps" do
    test "creating a poll with 41 slots is rejected" do
      %{user: user} = seed_booking_account("1", "slotcap-host", "Etc/UTC")

      base = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

      slots =
        for offset <- 0..40 do
          start_time = DateTime.add(base, offset * 60, :minute)
          %{start_time: start_time, end_time: DateTime.add(start_time, 30, :minute)}
        end

      assert length(slots) == 41

      assert {:error, :too_many_slots} =
               Polls.create_poll(user.id, %{
                 title: "Too many options",
                 duration_minutes: 30,
                 timezone: "Etc/UTC",
                 slots: slots
               })
    end

    test "a link for one participant more than the cap is refused" do
      %{user: user} = seed_booking_account("1", "partcap-host", "Etc/UTC")
      poll = insert(:poll, user: user, status: :open)

      for n <- 1..PollSchema.max_participants() do
        insert(:poll_participant, poll: poll, email: "full-#{n}@example.com")
      end

      {:ok, loaded} = Polls.get_poll_for_voting(poll.token)

      assert {:error, :poll_full} =
               Voting.request_link(loaded, %{name: "Overflow", email: "over@example.com"})
    end
  end
end
