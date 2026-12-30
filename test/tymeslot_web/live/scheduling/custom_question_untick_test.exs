defmodule TymeslotWeb.Live.Scheduling.CustomQuestionUntickTest do
  @moduledoc """
  A booker who unticks a custom question's checkbox takes the answer back, on
  every shipped theme, with the params a browser sends
  (`BookingDriver.untick/3`). `TymeslotWeb.E2E.CustomQuestionUntickTest` walks
  the same journeys in a browser. Clicks that arrive together, before the page
  has answered the first, all count.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :live
  @moduletag :custom_fields

  import Mox
  import Tymeslot.Factory
  import Tymeslot.JourneyFixtureHelpers
  import Tymeslot.TestHelpers.Eventually

  alias Tymeslot.CustomFields
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.BookingDriver.Page
  alias TymeslotWeb.ThemeTestMatrix

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()
    :ok
  end

  @email "untick@example.com"

  @topics %{
    "id" => "cf-topics",
    "type" => "multi_select",
    "label" => "Topics",
    "required" => false,
    "position" => 0,
    "options" => [
      %{"key" => "design", "label" => "Design"},
      %{"key" => "pricing", "label" => "Pricing"}
    ]
  }

  @note %{
    "id" => "cf-note",
    "type" => "note",
    "label" => "Recording",
    "body" => "The call may be recorded.",
    "required" => false,
    "position" => 0
  }

  for theme <- ThemeTestMatrix.all() do
    describe "#{theme.name}:" do
      @describetag theme_id: theme.id
      @describetag :capture_log

      test "an option unticked is not booked", %{conn: conn, theme_id: theme_id} do
        %{profile: profile} = seed(theme_id, @topics)

        view = open_question(conn, profile, "cf-topics")
        BookingDriver.answer(view, "cf-topics", ["design", "pricing"])
        BookingDriver.untick(view, "cf-topics", "design")
        book(view)

        assert booked_answers() == %{"cf-topics" => ["pricing"]}
      end

      test "two options ticked before the page answers are both booked",
           %{conn: conn, theme_id: theme_id} do
        %{profile: profile} = seed(theme_id, @topics)

        view = open_question(conn, profile, "cf-topics")
        click_together(view, "cf-topics", ["design", "pricing"])
        book(view)

        assert %{"cf-topics" => booked} = booked_answers()
        assert Enum.sort(booked) == ["design", "pricing"]
      end

      test "an optional note unticked again does not hold the booking up",
           %{conn: conn, theme_id: theme_id} do
        %{profile: profile} = seed(theme_id, @note)

        view = open_question(conn, profile, "cf-note")
        BookingDriver.answer(view, "cf-note", "acknowledge")
        BookingDriver.untick(view, "cf-note", "acknowledge")
        book(view)

        assert booked_answers() == %{"cf-note" => nil}
      end

      test "an option carried over by a reschedule comes off at the first click",
           %{conn: conn, theme_id: theme_id} do
        %{user: user, profile: profile, meeting_types: [meeting_type]} = seed(theme_id, @topics)
        start_time = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

        meeting =
          insert(:meeting,
            organizer_user_id: user.id,
            organizer_email: user.email,
            meeting_type_id: meeting_type.id,
            duration: 30,
            start_time: start_time,
            end_time: DateTime.add(start_time, 30, :minute),
            attendee_email: @email,
            custom_fields_snapshot: CustomFields.snapshot_for(meeting_type),
            custom_field_answers: %{"cf-topics" => ["design", "pricing"]}
          )

        view = open_question(conn, profile, "cf-topics", reschedule_meeting_uid: meeting.uid)
        BookingDriver.untick(view, "cf-topics", "design")

        refute has_element?(view, "[data-question='cf-topics'][data-value='design'][checked]")
        assert has_element?(view, "[data-question='cf-topics'][data-value='pricing'][checked]")
      end
    end
  end

  defp seed(theme_id, question) do
    seed_organiser(theme_id, "untick-host-#{theme_id}",
      types: [[name: "Quick Chat", duration_minutes: 30, custom_fields: [question]]]
    )
  end

  defp open_question(conn, profile, question, query \\ []) do
    query = URI.encode_query([{:timezone, "Etc/UTC"} | query])
    {:ok, view, _html} = live(conn, "/#{profile.username}?#{query}")

    BookingDriver.choose_meeting_type(view, "quick-chat")
    BookingDriver.continue(view)
    BookingDriver.pick_first_slot(view)

    # A theme that asks its questions beside the picker shows them already.
    unless has_element?(view, "[data-question='#{question}']"), do: BookingDriver.continue(view)

    view
  end

  # Clicks each choice while the page is held up, so that every click waits in
  # its mailbox before it handles the first. The clicks go to LiveViewTest's
  # client as its own message, because `render_click/1` waits for the page to
  # answer before it sends the click, so two of them never wait together.
  defp click_together(view, question, choices) do
    %{proxy: {_ref, _topic, client}} = view
    # As every `BookingDriver` click does, for its `continue/1` to follow.
    Page.remember(view)
    :ok = :sys.suspend(view.pid)
    {:message_queue_len, waiting} = Process.info(view.pid, :message_queue_len)

    clicks =
      for choice <- choices do
        element = element(view, "[data-question='#{question}'][data-value='#{choice}']")
        click = make_ref()
        send(client, {:sync_render_event, element, :click, %{}, {self(), click}})
        click
      end

    eventually(fn ->
      {:message_queue_len, queued} = Process.info(view.pid, :message_queue_len)
      queued >= waiting + length(choices)
    end)

    :ok = :sys.resume(view.pid)
    for click <- clicks, do: assert_receive({^click, {:ok, _html}}, 5_000)
  end

  defp book(view) do
    unless has_element?(view, "form[data-fact='attendee']"), do: BookingDriver.continue(view)

    BookingDriver.submit(view, %{name: "Ana Silva", email: @email})
    BookingDriver.await_confirmation(view)
  end

  defp booked_answers,
    do: Repo.get_by!(MeetingSchema, attendee_email: @email).custom_field_answers
end
