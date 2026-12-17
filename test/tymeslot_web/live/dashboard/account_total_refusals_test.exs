defmodule TymeslotWeb.Dashboard.AccountTotalRefusalsTest do
  @moduledoc """
  A host who is already at their total of meeting types, calendar
  integrations or video integrations (`Tymeslot.AccountLimits.AccountTotals`) and
  submits the form that would add one is told why, on the page they are on,
  and nothing is created. Each test lowers the total to what the host already
  holds, so it fails when the form stops surfacing the refusal or when the
  context stops enforcing it.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :security
  @moduletag :meeting_types
  @moduletag :integrations
  @moduletag :live

  import Ecto.Query, only: [where: 3]
  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo

  setup :verify_on_exit!
  setup :setup_dashboard_user

  setup do
    with_scoped_config(:tymeslot, feature_access_checker: Tymeslot.Features.DefaultAccessChecker)
    :ok
  end

  defp cap(kind, maximum), do: with_scoped_config(:tymeslot, :account_totals, [{kind, maximum}])

  defp type_names(user),
    do: user.id |> MeetingTypes.get_all_meeting_types() |> Enum.map(& &1.name)

  defp count(schema, user), do: Repo.aggregate(where(schema, [r], r.user_id == ^user.id), :count)

  test "the new meeting type form says the total is reached and creates nothing", %{
    conn: conn,
    user: user
  } do
    cap(:meeting_types, 1)
    insert(:meeting_type, user: user, name: "Already here")

    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")
    view |> element("button", "Add Meeting Type") |> render_click()

    view
    |> element(~s|input[name="meeting_type[name]"]|)
    |> render_change(%{"meeting_type" => %{"name" => "One too many"}})

    view
    |> element(~s|input[name="meeting_type[duration]"]|)
    |> render_change(%{"meeting_type" => %{"duration" => "20"}})

    view |> form("form[phx-submit='create_meeting_type']") |> render_submit()

    assert has_element?(
             view,
             "#app-flash-group-error",
             "An account can have at most 1 meeting type, and you have reached that."
           )

    refute render(view) =~ "Meeting type created"
    assert type_names(user) == ["Already here"]
  end

  test "duplicating a meeting type at the total says so and adds no copy", %{
    conn: conn,
    user: user
  } do
    cap(:meeting_types, 1)
    source = insert(:meeting_type, user: user, name: "Discovery Call")

    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("[phx-click='duplicate_type'][phx-value-id='#{source.id}']")
    |> render_click()

    assert has_element?(
             view,
             "#app-flash-group-error",
             "An account can have at most 1 meeting type, and you have reached that."
           )

    assert type_names(user) == ["Discovery Call"]
  end

  @propfind_response """
  <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
    <D:response>
      <D:href>/calendars/user/work/</D:href>
      <D:propstat>
        <D:prop>
          <D:displayname>Work</D:displayname>
          <D:resourcetype><D:collection/><C:calendar/></D:resourcetype>
        </D:prop>
        <D:status>HTTP/1.1 200 OK</D:status>
      </D:propstat>
    </D:response>
  </D:multistatus>
  """

  @tag :capture_log
  test "the calendar form at the total says so and connects nothing", %{conn: conn, user: user} do
    cap(:calendar_integrations, 1)
    insert(:calendar_integration, user: user, provider: "google", is_active: true)

    stub(Tymeslot.HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 207, body: @propfind_response}}
    end)

    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

    view
    |> element("button[phx-click='connect_provider'][phx-value-provider='caldav']")
    |> render_click()

    view
    |> form("#calendar-discovery-form-caldav", %{
      "integration" => %{
        "name" => "Second calendar",
        "url" => "https://caldav.example.com",
        "username" => "user",
        "password" => "pass"
      }
    })
    |> render_submit()

    render_async(view)
    view |> form("#calendar-integration-form-caldav") |> render_submit()

    html = render(view)

    assert html =~
             "An account can have at most 1 calendar integration, and you have reached that."

    refute html =~ "Calendar integration added successfully"
    assert count(CalendarIntegrationSchema, user) == 1
  end

  test "the video form at the total says so and connects nothing", %{conn: conn, user: user} do
    cap(:video_integrations, 1)
    insert(:video_integration, user: user)

    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

    view
    |> element("button[phx-click='setup_provider'][phx-value-provider='custom']")
    |> render_click()

    view
    |> form("#custom-video-config-modal form", %{
      "integration" => %{
        "name" => "Team Room",
        "custom_meeting_url" => "https://meet.jit.si/team-room"
      }
    })
    |> render_submit()

    assert render(view) =~
             "An account can have at most 1 video integration, and you have reached that."

    assert count(VideoIntegrationSchema, user) == 1
  end
end
