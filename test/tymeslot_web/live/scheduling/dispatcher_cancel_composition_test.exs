defmodule TymeslotWeb.Live.Scheduling.DispatcherCancelCompositionTest do
  @moduledoc """
  Composition tests for the dispatcher's cancel/keep meeting entry
  points — `TymeslotWeb.Themes.Core.Dispatcher.handle_event/3` with
  `live_action: :cancel`, delegating to
  `TymeslotWeb.Themes.Core.MeetingManagement`.

  Covered gaps from the public audit:

    * Cancel on an already-cancelled meeting — the validation layer
      must surface a clean error page on mount, never crash or
      silently double-cancel.
    * Cancel of a meeting that already started — the time-policy gate
      must win before we ever reach the Bookings.Cancel module.
    * Rate-limit exceeded on cancel — user sees a specific flash and
      the meeting stays 'confirmed' in the DB; the rate limiter is
      the only defence against an attacker spamming cancels.
    * `keep_meeting` click — flips the socket flag and renders the
      kept view without touching the DB row.

  Reschedule is not exercised here — the reschedule route reuses the
  full booking flow, whose happy and error paths are already covered
  by `public_booking_happy_path_test.exs` and the new
  `booking_submit_composition_test.exs`.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :scheduling
  @moduletag :live

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.RateLimiterTestHelpers, only: [exhaust_limit!: 2]
  import Tymeslot.Test.ChannelFanoutJobs, only: [run_channel_fanout: 0]

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Plug.HTML
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.TelegramWorker
  alias TymeslotWeb.ThemeMeetingTestCases
  alias TymeslotWeb.ThemeTestMatrix

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()

    user = insert(:user)

    profile =
      insert(:profile,
        user: user,
        username: "canceller",
        booking_theme: "1",
        timezone: "America/New_York"
      )

    %{user: user, profile: profile}
  end

  @tag :capture_log
  test "mount of cancel route for an already-cancelled meeting surfaces a clean error page",
       %{conn: conn, user: user, profile: profile} do
    meeting =
      insert(:meeting,
        organizer_user: user,
        organizer_user_id: user.id,
        organizer_name: user.name,
        attendee_timezone: profile.timezone,
        status: :cancelled
      )

    # The dispatcher's `validate_and_load_meeting/3` blocks before the
    # cancel button is rendered — it redirects home with a flash from
    # `Policy.can_cancel_meeting?/1`. The user cannot reach the cancel
    # UI for an already-cancelled meeting, which is exactly what we
    # want — the alternative (rendering cancel + silently no-oping on
    # click) would confuse attendees and organisers alike.
    assert {:error, {:redirect, %{to: "/canceller", flash: flash}}} =
             live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel")

    assert flash["error"] == "This booking has already been cancelled or moved."
  end

  @tag :capture_log
  test "cancel-click on a meeting cancelled since the page loaded says it was already cancelled",
       %{conn: conn, user: user, profile: profile} do
    meeting =
      insert(:meeting,
        organizer_user: user,
        organizer_user_id: user.id,
        organizer_name: user.name,
        attendee_timezone: profile.timezone,
        status: :confirmed
      )

    {:ok, view, _html} =
      live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel")

    # The host cancels from their dashboard while the attendee's page,
    # loaded while the meeting was still confirmed, is open.
    assert {:ok, _cancelled} = Cancel.execute(meeting, caller: :organizer)

    view |> element("[data-testid='cancel-meeting']") |> render_click()

    assert render(view) =~ "This booking was already cancelled."
  end

  # The organiser's own reminder email carries this page's link too.
  describe "who the host's chat hears cancelled it" do
    setup %{user: user, profile: profile} do
      with_scoped_config(:tymeslot, telegram_notifications_allowed: true)
      insert(:telegram_integration, user: user, events: ["meeting.cancelled"])

      meeting =
        insert(:meeting,
          organizer_user: user,
          organizer_user_id: user.id,
          organizer_name: user.name,
          attendee_timezone: profile.timezone,
          status: :confirmed
        )

      %{path: "/#{profile.username}/meeting/#{meeting.uid}/cancel"}
    end

    test "the attendee, for a visitor", %{conn: conn, path: path} do
      assert cancelled_by(conn, path) == "attendee"
    end

    test "the host, when signed in", %{conn: conn, path: path, user: user} do
      assert conn |> init_test_session(%{}) |> log_in_user(user) |> cancelled_by(path) == "host"
    end

    test "the attendee, for someone else signed in", %{conn: conn, path: path} do
      assert conn |> init_test_session(%{}) |> log_in_user(insert(:user)) |> cancelled_by(path) ==
               "attendee"
    end

    defp cancelled_by(conn, path) do
      {:ok, view, _html} = live(conn, path)
      view |> element("[data-testid='cancel-meeting']") |> render_click()

      run_channel_fanout()
      assert [%{args: args}] = all_enqueued(worker: TelegramWorker)
      args["acted_by"]
    end
  end

  @tag :capture_log
  test "mount of cancel route for a past meeting is refused by the time policy",
       %{conn: conn, user: user, profile: profile} do
    past_start =
      DateTime.utc_now()
      |> DateTime.add(-2, :hour)
      |> DateTime.truncate(:second)

    meeting =
      insert(:meeting,
        organizer_user: user,
        organizer_user_id: user.id,
        organizer_name: user.name,
        attendee_timezone: profile.timezone,
        status: :confirmed,
        start_time: past_start,
        end_time: DateTime.add(past_start, 30 * 60, :second)
      )

    # The time-policy branch fires inside `validate_and_load_meeting/3`
    # — "has already started" / "has already occurred" depending on
    # the offset. Either way the user is kicked home with a flash
    # rather than landing on a stale cancel page.
    assert {:error, {:redirect, %{to: "/canceller", flash: flash}}} =
             live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel")

    assert flash["error"] =~ "already"
  end

  @tag :capture_log
  test "cancel-click when the rate limit is exhausted preserves the meeting and flashes the limiter's message",
       %{conn: conn, user: user, profile: profile} do
    meeting =
      insert(:meeting,
        organizer_user: user,
        organizer_user_id: user.id,
        organizer_name: user.name,
        attendee_timezone: profile.timezone,
        status: :confirmed
      )

    {:ok, view, _html} =
      live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel")

    # The scheduling LiveView captures client_ip during mount; the rate
    # limiter keys on that exact string. Saturate the cancel bucket for
    # the mount's IP so the next click lands in the `{:error,
    # :rate_limited, _}` arm of `MeetingManagement.handle_meeting_event/3`.
    client_ip = :sys.get_state(view.pid).socket.assigns[:client_ip] || "unknown"

    Enum.each(1..10, fn _i ->
      RateLimiter.check(:meeting_cancel, client_ip)
    end)

    view |> element("[data-testid='cancel-meeting']") |> render_click()

    rendered = render(view)
    assert rendered =~ "limit of 10 meeting cancellation"

    # Meeting must NOT be cancelled — otherwise a rate-limited attacker
    # is still succeeding, which defeats the limiter.
    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
  end

  @tag :capture_log
  test "keep-click when the rate limit is exhausted flashes the limiter's message and does not show the kept state",
       %{conn: conn, user: user, profile: profile} do
    meeting =
      insert(:meeting,
        organizer_user: user,
        organizer_user_id: user.id,
        organizer_name: user.name,
        attendee_timezone: profile.timezone,
        status: :confirmed
      )

    {:ok, view, _html} =
      live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel")

    client_ip = :sys.get_state(view.pid).socket.assigns[:client_ip] || "unknown"
    refusal = exhaust_limit!(:meeting_keep, client_ip)

    view |> element("[data-testid='keep-meeting']") |> render_click()

    rendered = render(view)
    assert rendered =~ HTML.html_escape(refusal)
    refute rendered =~ "still scheduled as planned"
    assert has_element?(view, "[data-testid='cancel-meeting']")
    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
  end

  @tag :capture_log
  test "cancel page renders the meeting clock shifted into the attendee's timezone, not raw UTC",
       %{conn: conn, user: user, profile: profile} do
    meeting =
      insert(:meeting,
        organizer_user: user,
        organizer_user_id: user.id,
        organizer_name: user.name,
        attendee_timezone: profile.timezone,
        status: :confirmed
      )

    {:ok, view, _html} =
      live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel")

    # Real dispatcher wiring end to end: a wiring regression (dispatcher not
    # surfacing organizer_profile, a theme view passing the wrong assign)
    # would render the raw UTC clock instead and fail this assertion.
    ThemeMeetingTestCases.assert_meeting_details_rendered(
      view,
      meeting,
      meeting.organizer_name,
      meeting.duration
    )
  end

  @tag :capture_log
  test "keep_meeting click flips the view into the kept state without touching the DB",
       %{conn: conn, user: user, profile: profile} do
    meeting =
      insert(:meeting,
        organizer_user: user,
        organizer_user_id: user.id,
        organizer_name: user.name,
        attendee_timezone: profile.timezone,
        status: :confirmed
      )

    {:ok, view, _html} =
      live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel")

    view |> element("[data-testid='keep-meeting']") |> render_click()

    rendered = render(view)
    assert rendered =~ "still scheduled as planned"

    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
  end

  # The cancel page has no booking journey: a booking event pushed at it is
  # ignored, never an error card.
  @tag :capture_log
  test "a step-indicator click or a step event pushed at the cancel page leaves it as it was",
       %{conn: conn, user: user, profile: profile} do
    meeting =
      insert(:meeting,
        organizer_user: user,
        organizer_user_id: user.id,
        organizer_name: user.name,
        attendee_timezone: profile.timezone,
        status: :confirmed
      )

    {:ok, view, _html} =
      live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel")

    render_hook(view, "navigate_to_step", %{"step" => "1"})
    send(view.pid, {:step_event, :schedule, :next_step, nil})

    assert has_element?(view, "[data-testid='cancel-meeting']")
    assert has_element?(view, "[data-testid='keep-meeting']")
    refute has_element?(view, "#scheduling-error")
    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
  end

  for theme <- ThemeTestMatrix.all() do
    @tag :capture_log
    test "#{theme.name}: the cancel page states the duration in the visitor's language",
         %{conn: conn, user: user, profile: profile} do
      profile |> Changeset.change(booking_theme: unquote(theme.id)) |> Repo.update!()
      meeting = insert(:meeting, organizer_user: user, organizer_user_id: user.id, duration: 60)

      {:ok, _view, html} =
        live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel?locale=de")

      assert html =~ unquote(theme.wrapper_class)
      assert html =~ "60 Min."
      refute html =~ "60 min<"
    end
  end

  @tag :capture_log
  test "a refused cancel explains itself in the visitor's language",
       %{conn: conn, user: user, profile: profile} do
    meeting =
      insert(:meeting, organizer_user: user, organizer_user_id: user.id, status: :cancelled)

    assert {:error, {:redirect, %{to: "/canceller", flash: flash}}} =
             live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel?locale=de")

    assert flash["error"] == "Diese Buchung wurde bereits storniert oder verschoben."
  end

  @tag :capture_log
  test "an unknown meeting is reported without the internal wording",
       %{conn: conn, profile: profile} do
    assert {:error, {:redirect, %{to: "/canceller", flash: flash}}} =
             live(conn, "/#{profile.username}/meeting/#{UUID.generate()}/cancel")

    assert flash["error"] == "This meeting could not be found. Please refresh and try again."
  end

  @tag :capture_log
  test "an expired meeting's refusal is translated too",
       %{conn: conn, user: user, profile: profile} do
    # A lapsed approval request, as `Approval.expire/1` leaves it.
    meeting =
      insert(:meeting,
        organizer_user: user,
        organizer_user_id: user.id,
        status: :expired,
        approval_resolved_at: DateTime.utc_now(:second)
      )

    assert {:error, {:redirect, %{to: "/canceller", flash: flash}}} =
             live(conn, "/#{profile.username}/meeting/#{meeting.uid}/cancel?locale=de")

    assert flash["error"] == "Ein abgelaufener Termin kann nicht abgesagt werden"
  end
end
