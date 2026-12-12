defmodule TymeslotWeb.OnboardingLive.ConfirmIdentityTest do
  @moduledoc """
  Journeys through the recent sign-in guard in onboarding's calendar step: a
  host whose sign-in is no longer recent is asked to confirm who they are
  before the CalDAV form opens, or when saving it is refused, and can connect
  the calendar once confirmed.
  """
  use TymeslotWeb.ConnCase, async: true

  @moduletag :onboarding
  @moduletag :auth
  @moduletag :security
  @moduletag :live

  import Mox
  import Phoenix.LiveViewTest
  import TymeslotWeb.OnboardingTestHelpers

  alias Tymeslot.Integrations.Calendar

  setup :verify_on_exit!

  @password "Password123!"
  @dialog "#confirm-identity-modal"

  @propfind_calendar_response """
  <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
    <D:response>
      <D:href>/calendars/user/personal/</D:href>
      <D:propstat>
        <D:prop>
          <D:displayname>Personal</D:displayname>
          <D:resourcetype>
            <D:collection/>
            <C:calendar/>
          </D:resourcetype>
        </D:prop>
        <D:status>HTTP/1.1 200 OK</D:status>
      </D:propstat>
    </D:response>
  </D:multistatus>
  """

  setup do
    Mox.stub(Tymeslot.HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 207, body: @propfind_calendar_response}}
    end)

    :ok
  end

  defp confirm(view) do
    view
    |> form("#confirm-identity-form", confirm_identity: %{password: @password})
    |> render_submit()
  end

  defp submit_caldav(view) do
    view
    |> form("#caldav-form", %{
      "url" => "https://cal.example.com",
      "username" => "alice",
      "password" => "secret"
    })
    |> render_submit()

    render_async(view, 2000)
  end

  test "asks before the CalDAV form opens when the sign-in has lapsed, and opens it once confirmed",
       %{conn: conn} do
    {:ok, view, _html, user} = setup_onboarding(conn)
    view = navigate_to_calendar_step(view)
    age_sessions(user)

    open_caldav_form(view)

    assert has_element?(view, @dialog, "Confirm it's you")
    refute has_element?(view, "#caldav-form")

    confirm(view)
    refute has_element?(view, @dialog)

    open_caldav_form(view)
    assert has_element?(view, "#caldav-form")
  end

  test "a save refused for a lapsed sign-in goes through once confirmed, with what was typed",
       %{conn: conn} do
    {:ok, view, _html, user} = setup_onboarding(conn)
    view = navigate_to_calendar_step(view)
    open_caldav_form(view)
    age_sessions(user)

    submit_caldav(view)

    assert has_element?(view, @dialog, "Confirm it's you")
    assert Calendar.list_integrations(user.id) == []
    assert has_element?(view, "#caldav-form input[value='alice']")

    confirm(view)
    refute has_element?(view, @dialog)

    submit_caldav(view)

    assert [%{provider: "caldav"}] = Calendar.list_integrations(user.id)
    assert has_element?(view, "div.onboarding-connected-calendar")
  end
end
