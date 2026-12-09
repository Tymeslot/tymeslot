defmodule TymeslotWeb.Themes.ConfirmationApprovalTest do
  use TymeslotWeb.ConnCase, async: true

  @moduledoc """
  The confirmation screen must never tell an invitee their booking is
  confirmed while the meeting is actually held for the host's approval:
  heading, badge, email-sent copy, calendar affordance and closing help
  text all have to agree with the "Not confirmed yet" notice, in both
  themes, and in owner preview where the meeting itself is a mock.
  """
  @moduletag :themes

  import Phoenix.LiveViewTest
  import Tymeslot.Factory

  alias TymeslotWeb.Themes.Shared.ApprovalDisplay

  alias TymeslotWeb.Themes.Quill.Scheduling.Components.ConfirmationComponent,
    as: QuillConfirmation

  alias TymeslotWeb.Themes.Rhythm.Scheduling.Components.ConfirmationComponent,
    as: RhythmConfirmation

  describe "ApprovalDisplay.awaiting_approval?/1" do
    test "true when the meeting's own status is awaiting_approval" do
      assert ApprovalDisplay.awaiting_approval?(%{meeting_status: :awaiting_approval})
    end

    test "false when the meeting's own status is confirmed, even on a gated type" do
      refute ApprovalDisplay.awaiting_approval?(%{
               meeting_status: :confirmed,
               meeting_type: build(:meeting_type, requires_approval: true)
             })
    end

    test "falls back to the meeting type flag when no status has been assigned" do
      assert ApprovalDisplay.awaiting_approval?(%{
               meeting_type: build(:meeting_type, requires_approval: true)
             })

      refute ApprovalDisplay.awaiting_approval?(%{
               meeting_type: build(:meeting_type, requires_approval: false)
             })
    end

    test "owner preview always answers from the meeting type, not the mock status" do
      assert ApprovalDisplay.awaiting_approval?(%{
               owner_preview: true,
               meeting_status: :confirmed,
               meeting_type: build(:meeting_type, requires_approval: true)
             })
    end
  end

  describe "Quill confirmation screen" do
    test "held request: no confirmed-only copy, and held-specific copy instead" do
      html = render_quill(held_assigns())

      assert html =~ "Request sent!"
      assert html =~ "confirmation-badge--pending"
      refute html =~ "Confirmation sent to"
      assert html =~ "Sent to"
      assert html =~ "Add tentative hold to calendar"
      refute html =~ "Add to calendar<"
      assert html =~ "Your request email has a link to withdraw it"
      refute html =~ "Check your confirmation email"
      assert html =~ "your request to"
      refute html =~ "your request with"
    end

    test "confirmed booking: unchanged copy and no pending styling" do
      html = render_quill(confirmed_assigns())

      assert html =~ "Confirmation sent to"
      refute html =~ "confirmation-badge--pending"
      assert html =~ "Add to calendar"
      refute html =~ "Add tentative hold to calendar"
      assert html =~ "Check your confirmation email"
    end

    test "owner preview of a gated type renders the held screen despite the mock status" do
      html =
        render_quill(
          confirmed_assigns()
          |> Map.put(:owner_preview, true)
          |> Map.put(:meeting_type, build(:meeting_type, requires_approval: true))
        )

      assert html =~ "Request sent!"
      assert html =~ "confirmation-badge--pending"
    end
  end

  describe "Rhythm confirmation screen" do
    test "held request: badge and closing text switch, heading says request sent" do
      html = render_rhythm(held_assigns())

      assert html =~ "Request sent!"
      assert html =~ "success-badge-inner--pending"
      assert html =~ "Add tentative hold to calendar"
      refute html =~ "Add to calendar<"
      assert html =~ "Your request email has a link to withdraw it"
      refute html =~ "Check your email for reschedule options"
      assert html =~ "your request to"
      refute html =~ "your request with"
    end

    # The badge reads minutes, never the duration slug the flow carries.
    test "without a meeting type, the duration badge shows minutes" do
      html = render_rhythm(Map.put(confirmed_assigns(), :meeting_type, nil))

      assert html =~ ~r/class="ticket-badge">\s*30 min\s*</
      refute html =~ "30-minutes"
    end

    test "confirmed booking: unchanged copy and no pending styling" do
      html = render_rhythm(confirmed_assigns())

      refute html =~ "success-badge-inner--pending"
      assert html =~ "Add to calendar"
      assert html =~ "Check your email for reschedule options"
    end
  end

  # The link goes wherever `TymeslotWeb.Themes.Shared.PathHandlers.calendar_ics_path/1`
  # says: a group booker's own seat rather than the shared slot, a solo
  # booking's meeting, and nowhere when there is nothing to download.
  describe "the \"Add to calendar\" link" do
    for {theme, render} <- [quill: :render_quill, rhythm: :render_rhythm] do
      test "#{theme}: points at the seat's own file for a group booking" do
        html =
          unquote(render)(Map.merge(confirmed_assigns(), %{meeting_uid: nil, seat_token: "tok"}))

        assert calendar_href(html) == "/seat/tok/calendar.ics"
      end

      test "#{theme}: points at the meeting's file for a solo booking" do
        html = unquote(render)(confirmed_assigns())

        assert calendar_href(html) == "/hostuser/meeting/abc123/calendar.ics"
      end

      test "#{theme}: is hidden when there is nothing to download" do
        html = unquote(render)(Map.put(confirmed_assigns(), :meeting_uid, nil))

        refute html =~ ~s(data-testid="add-to-calendar")
      end
    end
  end

  # `PathHandlers.google_calendar_path/1` decides: the same entry as the
  # file's link, opened in a new tab, and none for a held request, which
  # Google's form cannot mark as tentative.
  describe "the \"Add to Google Calendar\" link" do
    for {theme, render} <- [quill: :render_quill, rhythm: :render_rhythm] do
      test "#{theme}: opens the meeting's entry in a new tab for a solo booking" do
        [link] = google_link(unquote(render)(confirmed_assigns()))

        assert Floki.attribute(link, "href") == ["/hostuser/meeting/abc123/google-calendar"]
        assert Floki.attribute(link, "target") == ["_blank"]
        assert Floki.attribute(link, "rel") == ["noopener noreferrer"]
      end

      test "#{theme}: opens the seat's own entry for a group booking" do
        html =
          unquote(render)(Map.merge(confirmed_assigns(), %{meeting_uid: nil, seat_token: "tok"}))

        assert [link] = google_link(html)
        assert Floki.attribute(link, "href") == ["/seat/tok/google-calendar"]
      end

      test "#{theme}: is left out for a held request, which still offers the tentative file" do
        html = unquote(render)(held_assigns())

        assert google_link(html) == []
        assert calendar_href(html) == "/hostuser/meeting/abc123/calendar.ics"
      end

      test "#{theme}: is left out when nothing was booked" do
        html = unquote(render)(Map.put(confirmed_assigns(), :meeting_uid, nil))

        assert google_link(html) == []
      end
    end
  end

  defp google_link(html) do
    html
    |> Floki.parse_fragment!()
    |> Floki.find("[data-testid='add-to-google-calendar']")
  end

  defp calendar_href(html) do
    assert [href] =
             html
             |> Floki.parse_fragment!()
             |> Floki.attribute("[data-testid='add-to-calendar']", "href")

    href
  end

  defp held_assigns do
    Map.put(base_assigns(), :meeting_status, :awaiting_approval)
  end

  defp confirmed_assigns do
    Map.put(base_assigns(), :meeting_status, :confirmed)
  end

  defp base_assigns do
    %{
      id: "confirmation-step",
      locale: "en",
      duration: "30-minutes",
      username_context: "hostuser",
      selected_date: "2026-09-10",
      selected_time: "10:00",
      user_timezone: "UTC",
      email: "guest@example.com",
      guest_emails: [],
      name: "Alice",
      organizer_profile: build(:profile, full_name: "Jane Organizer"),
      meeting_type: build(:meeting_type, requires_approval: false),
      meeting_uid: "abc123",
      seat_token: nil,
      custom_fields_snapshot: [],
      custom_field_answers: %{},
      is_rescheduling: false
    }
  end

  defp render_quill(assigns), do: render_component(QuillConfirmation, assigns)
  defp render_rhythm(assigns), do: render_component(RhythmConfirmation, assigns)
end
