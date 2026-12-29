defmodule TymeslotWeb.E2E.CustomQuestionUntickTest do
  @moduledoc """
  A booker who unticks a custom question's checkbox takes the answer back.

  LiveView's client leaves `value` out of the click it sends for an unticked
  checkbox, even one given as `phx-value-value`. LiveViewTest sends it either
  way, so only a browser proves that the option names itself in a form that
  survives the untick.
  """
  use TymeslotWeb.BrowserCase, async: false

  alias Ecto.Changeset
  alias Tymeslot.CustomFields
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias TymeslotWeb.E2E.BookerSteps
  alias TymeslotWeb.E2E.HostSite
  alias TymeslotWeb.ThemeTestMatrix

  @moduletag :e2e
  @moduletag :custom_fields
  @moduletag :themes
  @moduletag sync: :browser

  @email "jane@example.com"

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

      test "an option ticked by mistake is not booked", %{conn: conn, theme_id: theme_id} do
        {profile, meeting_type} = create_host(theme_id, @topics)

        conn
        |> visit(booking_path(profile, meeting_type))
        |> open_question("cf-topics")
        |> tick("cf-topics", "design")
        |> tick("cf-topics", "pricing")
        |> untick("cf-topics", "design")
        |> book()

        assert booked_answers(@email) == %{"cf-topics" => ["pricing"]}
      end

      test "an optional note ticked and unticked again does not hold the booking up",
           %{conn: conn, theme_id: theme_id} do
        {profile, meeting_type} = create_host(theme_id, @note)

        conn
        |> visit(booking_path(profile, meeting_type))
        |> open_question("cf-note")
        |> tick("cf-note", "acknowledge")
        |> untick("cf-note", "acknowledge")
        |> book()

        assert booked_answers(@email) == %{"cf-note" => nil}
      end
    end
  end

  test "the first click on an option a reschedule carried over takes it off", %{conn: conn} do
    {profile, meeting_type} = create_host("1", @topics)
    start_time = DateTime.add(DateTime.utc_now(:second), 2, :day)

    meeting =
      insert(:meeting,
        organizer_user_id: profile.user_id,
        meeting_type_id: meeting_type.id,
        duration: 30,
        start_time: start_time,
        end_time: DateTime.add(start_time, 30, :minute),
        attendee_email: @email,
        custom_fields_snapshot: CustomFields.snapshot_for(meeting_type),
        custom_field_answers: %{"cf-topics" => ["design", "pricing"]}
      )

    conn
    |> visit("#{booking_path(profile, meeting_type)}?reschedule_meeting_uid=#{meeting.uid}")
    |> open_question("cf-topics")
    |> untick("cf-topics", "design")
    |> assert_has("label.is-selected:has(#{box("cf-topics", "pricing")})")
  end

  test "an option is taken off inside an embed too", %{conn: conn} do
    {profile, meeting_type} = create_host("1", @topics)

    site =
      HostSite.start!(%{
        "/" => HostSite.page(~s(<div id="tymeslot-booking" data-username="#{profile.username}"
                              data-theme="1" data-layout="column"></div>))
      })

    conn
    |> resize_window(1280, 900)
    |> visit(site <> "/")
    |> within_frame("#tymeslot-booking iframe[title='Booking Widget']", fn frame ->
      frame
      |> wait_for_live()
      |> click(
        "[data-fact='meeting_type'][data-value='#{MeetingTypes.effective_slug(meeting_type)}']"
      )
      |> open_question("cf-topics")
      |> tick("cf-topics", "design")
      |> untick("cf-topics", "design")
      |> book()
    end)

    assert booked_answers(@email) == %{"cf-topics" => []}
  end

  # ── Setup ──────────────────────────────────────────────────────────────

  defp create_host(theme_id, question) do
    user = create_onboarded_user()
    insert(:calendar_integration, user_id: user.id, user: user)

    {:ok, meeting_type} =
      :meeting_type
      |> insert(user: user, name: "Topics Call", duration_minutes: 30, is_active: true)
      |> MeetingTypes.update_meeting_type(%{"custom_fields" => [question]})

    profile =
      user.id
      |> Profiles.get_profile()
      |> Changeset.change(booking_theme: theme_id, allowed_embed_domains: ["127.0.0.1"])
      |> Repo.update!()

    {profile, meeting_type}
  end

  defp booking_path(profile, meeting_type),
    do: "/#{profile.username}/#{MeetingTypes.effective_slug(meeting_type)}"

  # ── Steps ──────────────────────────────────────────────────────────────

  # From the schedule to the question: past Next on a theme that has one; the
  # other themes show the question on the page the time was picked on.
  defp open_question(conn, question) do
    conn =
      conn
      |> wait_for_live()
      |> assert_has("[data-fact='date']:not([disabled]), [data-fact='slot']:not([disabled])")
      |> BookerSteps.pick_first_visible_day()
      |> BookerSteps.pick_first_free_slot()
      |> assert_has("[data-testid='next-step'], label:has(#{box(question)})")

    conn =
      if present?(conn, "[data-testid='next-step']"),
        do: BookerSteps.click_next_step(conn),
        else: conn

    assert_attached(conn, box(question))
  end

  defp tick(conn, question, value) do
    conn
    |> click_option(question, value)
    |> assert_has("label.is-selected:has(#{box(question, value)})")
  end

  defp untick(conn, question, value) do
    conn
    |> assert_has("label.is-selected:has(#{box(question, value)})")
    |> click_option(question, value)
    |> assert_has("label:not(.is-selected):has(#{box(question, value)})")
  end

  defp click_option(conn, question, value),
    do: click(conn, "css=label:has(#{box(question, value)})")

  defp box(question), do: "input[data-question='#{question}']"
  defp box(question, value), do: box(question) <> "[data-value='#{value}']"

  # A theme that asks its questions on a page of their own moves on first.
  defp book(conn) do
    conn =
      if present?(conn, "[data-testid='booking-form']"),
        do: conn,
        else: BookerSteps.pick_first(conn, "[data-intent='continue']")

    conn
    |> BookerSteps.fill_booking_form(@email)
    |> BookerSteps.click_submit_booking()
    |> assert_has("[data-testid='confirmation-heading']")
  end

  defp booked_answers(email),
    do: Repo.get_by!(MeetingSchema, attendee_email: email).custom_field_answers
end
