defmodule TymeslotWeb.Dashboard.MeetingTypeFormRedirectTest do
  @moduledoc """
  The meeting type form's redirect section: the address a new booking sends
  its booker to, and the switch passing the booking's details along. Both
  auto-save; an address that is not a full web address is refused beside
  the input, never saved, and never blocks the saving of other changes.
  Without access to the redirect the section is locked, or read-only with a
  way to remove the redirect when one is set.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.AppEnv
  alias Tymeslot.Integrations.Video
  alias Tymeslot.MeetingTypes

  setup :setup_dashboard_user

  setup %{user: user} do
    %{meeting_type: insert(:meeting_type, user: user, name: "Discovery Call")}
  end

  defp open_form(conn, meeting_type) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("button[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    view
  end

  defp type_url(view, url) do
    view
    |> element("[data-testid='redirect-url']")
    |> render_change(%{"meeting_type" => %{"redirect_url" => url}})
  end

  defp saved(meeting_type),
    do: MeetingTypes.get_meeting_type(meeting_type.id, meeting_type.user_id)

  test "is offered on the booking rules tab", %{conn: conn, meeting_type: meeting_type} do
    view = open_form(conn, meeting_type)

    assert has_element?(
             view,
             "#meeting-type-form-tabs-panel-booking [data-testid='redirect-url']"
           )

    html = render(view)
    assert html =~ "Pass event details to your redirected page"

    assert html =~
             "Include booking info like invitee name, email, and event time in the redirect URL"
  end

  test "saves a valid address and the switch", %{conn: conn, meeting_type: meeting_type} do
    view = open_form(conn, meeting_type)

    type_url(view, " https://example.com/thanks?src=tymeslot ")
    view |> element("[data-testid='redirect-pass-details-toggle']") |> render_click()

    saved = saved(meeting_type)
    assert saved.redirect_url == "https://example.com/thanks?src=tymeslot"
    assert saved.redirect_pass_details
  end

  test "refuses an invalid address beside the input and keeps the stored one",
       %{conn: conn, meeting_type: meeting_type} do
    {:ok, _type} =
      MeetingTypes.update_meeting_type(meeting_type, %{redirect_url: "https://example.com/ok"})

    view = open_form(conn, meeting_type)

    html = type_url(view, "javascript:alert(1)")

    assert html =~ "must be a full web address starting with http:// or https://"
    assert html =~ "Unsaved changes"
    assert saved(meeting_type).redirect_url == "https://example.com/ok"

    # Another change still saves, with the stored address, and the refusal
    # stays shown until the address is fixed.
    html = view |> element("[data-testid='redirect-pass-details-toggle']") |> render_click()

    assert saved(meeting_type).redirect_pass_details
    assert saved(meeting_type).redirect_url == "https://example.com/ok"
    assert html =~ "must be a full web address starting with http:// or https://"

    html = type_url(view, "https://example.com/fixed")

    refute html =~ "must be a full web address"
    assert saved(meeting_type).redirect_url == "https://example.com/fixed"
  end

  test "ties the refusal to the input for screen readers, beside its hint",
       %{conn: conn, meeting_type: meeting_type} do
    view = open_form(conn, meeting_type)

    refute has_element?(view, "#redirect-url[aria-invalid]")

    type_url(view, "javascript:alert(1)")

    assert has_element?(
             view,
             "#redirect-url[aria-invalid='true'][aria-describedby='redirect-url-error redirect-url-help']"
           )

    assert has_element?(view, "#redirect-url-error", "must be a full web address")
    assert has_element?(view, "#redirect-url-help")
  end

  test "keeps the refusal shown when a save of another field is refused",
       %{conn: conn, meeting_type: meeting_type} do
    view = open_form(conn, meeting_type)
    type_url(view, "javascript:alert(1)")

    view
    |> element("#meeting-type-scheduling-rules-buffer_before_minutes")
    |> render_change(%{"meeting_type" => %{"buffer_before_minutes" => "99999"}})

    assert has_element?(view, "#meeting-type-scheduling-rules-buffer_before_minutes-error")
    assert has_element?(view, "#redirect-url-error", "must be a full web address")

    type_url(view, "https://example.com/fixed")

    refute has_element?(view, "#redirect-url-error")
    assert has_element?(view, "#meeting-type-scheduling-rules-buffer_before_minutes-error")
  end

  test "keeps the refusal shown when the save fails on a video account switched off elsewhere",
       %{conn: conn, user: user} do
    video = insert(:video_integration, user: user)
    meeting_type = insert(:meeting_type, user: user, locations: [video_location(video)])

    view = open_form(conn, meeting_type)
    type_url(view, "javascript:alert(1)")
    {:ok, _video} = Video.set_integration_active(user.id, video.id, false)

    view |> element("[data-testid='redirect-pass-details-toggle']") |> render_click()

    assert has_element?(view, "span.text-red-500", "Couldn't save changes")
    refute saved(meeting_type).redirect_pass_details
    assert has_element?(view, "#redirect-url-error", "must be a full web address")
  end

  test "clearing the address turns the redirect off", %{conn: conn, meeting_type: meeting_type} do
    {:ok, _type} =
      MeetingTypes.update_meeting_type(meeting_type, %{redirect_url: "https://example.com/ok"})

    conn |> open_form(meeting_type) |> type_url("")

    assert saved(meeting_type).redirect_url == nil
  end

  test "says that a type asking for email confirmation does not redirect",
       %{conn: conn, user: user, meeting_type: meeting_type} do
    confirming =
      insert(:meeting_type, user: user, name: "Confirmed", requires_email_verification: true)

    assert has_element?(
             open_form(conn, confirming),
             "[data-testid='redirect-email-verification']",
             "are not redirected"
           )

    refute has_element?(
             open_form(conn, meeting_type),
             "[data-testid='redirect-email-verification']"
           )
  end

  describe "without the plan" do
    defmodule DenyRedirectChecker do
      @behaviour Tymeslot.Features.CheckerBehaviour
      @impl Tymeslot.Features.CheckerBehaviour
      def check_access(_user_id, :booking_redirect_allowed), do: {:error, :insufficient_plan}
      def check_access(_user_id, _feature), do: :ok
    end

    setup do
      assigns = AppEnv.get_env(:tymeslot, :feature_assigns, [])

      with_scoped_config(:tymeslot,
        feature_access_checker: DenyRedirectChecker,
        feature_assigns: Keyword.put(assigns, :booking_redirect_allowed, false),
        feature_placeholder_components: nil
      )
    end

    test "a type with no redirect shows it locked, and takes no forged change",
         %{conn: conn, meeting_type: meeting_type} do
      view = open_form(conn, meeting_type)

      assert has_element?(
               view,
               "[data-testid='redirect-locked']",
               "Redirecting after booking is not included in your current plan."
             )

      refute has_element?(view, "[data-testid='redirect-url']")

      form =
        with_target(view, "#meeting-type-form-wrapper-meeting-type-form-edit-#{meeting_type.id}")

      render_click(form, "toggle_redirect_pass_details", %{})

      render_change(form, "update_redirect_url", %{
        "meeting_type" => %{"redirect_url" => "https://example.com/forged"}
      })

      assert %{redirect_url: nil, redirect_pass_details: false} = saved(meeting_type)
    end

    test "a type with a redirect keeps it, paused, until the host removes it",
         %{conn: conn, user: user} do
      meeting_type =
        insert(:meeting_type,
          user: user,
          name: "Kept",
          redirect_url: "https://example.com/ok",
          redirect_pass_details: true
        )

      view = open_form(conn, meeting_type)

      assert has_element?(view, "[data-testid='redirect-paused']")
      assert has_element?(view, "[data-testid='redirect-url'][disabled]")

      # Saving another setting keeps the stored redirect.
      view
      |> element("input[name='meeting_type[name]']")
      |> render_change(%{"meeting_type" => %{"name" => "Renamed"}})

      assert %{name: "Renamed", redirect_url: "https://example.com/ok"} = saved(meeting_type)

      view |> element("[data-testid='redirect-remove']") |> render_click()

      assert %{redirect_url: nil, redirect_pass_details: false} = saved(meeting_type)
      assert has_element?(view, "[data-testid='redirect-locked']")
    end
  end
end
