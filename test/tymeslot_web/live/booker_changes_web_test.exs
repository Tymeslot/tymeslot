defmodule TymeslotWeb.BookerChangesWebTest do
  @moduledoc """
  The public cancel and reschedule pages of a booking whose meeting type
  leaves changes to the host: the visitor is sent to the host's page and
  asked to contact them, while a booking that could not be changed anyway
  still says why. And the confirmation of a new booking, which points to its
  email for a change only when that email carries the links.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Ecto.Query, only: [where: 2]
  import Mox
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.Factory
  import Tymeslot.MeetingTestHelpers

  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.Live.Scheduling.PreviewToken
  alias TymeslotWeb.Themes.Core.MeetingManagement
  alias TymeslotWeb.ThemeTestMatrix

  @moduletag :themes

  setup do
    username = "host-#{System.unique_integer([:positive])}"
    %{user: user} = create_user_with_profile(%{username: username})
    meeting_type = insert(:meeting_type, user: user, allow_booker_changes: false)

    meeting =
      insert_meeting_for_user(user, %{meeting_type_id: meeting_type.id, status: :confirmed})

    %{user: user, username: username, meeting: meeting}
  end

  for action <- ["cancel", "reschedule"] do
    test "the #{action} page asks the visitor to contact the host", ctx do
      assert {:error, {:redirect, %{to: to, flash: flash}}} =
               live(
                 build_conn(),
                 "/#{ctx.username}/meeting/#{ctx.meeting.uid}/#{unquote(action)}"
               )

      assert to == "/#{ctx.username}"
      assert flash["error"] =~ "please contact the host"
    end
  end

  test "a booking already cancelled says so first", ctx do
    meeting =
      insert_meeting_for_user(ctx.user, %{
        meeting_type_id: ctx.meeting.meeting_type_id,
        status: :cancelled
      })

    assert MeetingManagement.validate_and_load_meeting(meeting.uid, :cancel, ctx.user.id) ==
             {:error, :already_cancelled}
  end

  describe "the confirmation of a new booking" do
    # The two wordings of the note, in every theme's phrasing.
    @change ~r/Need to (reschedule|make changes)\?/
    @withdraw "has a link to withdraw it"

    setup tags do
      Mox.set_mox_from_context(tags)
      TestMocks.setup_all_mocks()

      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _id, _from, _to -> {:ok, []} end)

      :ok
    end

    for theme <- ThemeTestMatrix.all() do
      test "#{theme.slug}: points to the email's links only when it has them", %{conn: conn} do
        account =
          seed_booking_account(unquote(theme.id), "note-#{unquote(theme.slug)}", "Etc/UTC")

        assert confirmation(conn, account, []) =~ @change
        assert confirmation(conn, account, requires_approval: true) =~ @withdraw

        refute confirmation(conn, account, allow_booker_changes: false) =~ @withdraw

        refute confirmation(conn, account, allow_booker_changes: false, requires_approval: false) =~
                 @change
      end
    end

    test "says so in the host's own preview as well", %{conn: conn} do
      %{user: user} = account = seed_booking_account("1", "note-preview", "Etc/UTC")
      token = PreviewToken.sign(user.id)
      query = "?preview=true&preview_token=#{token}"

      assert confirmation(conn, account, [], query) =~ @change
      refute confirmation(conn, account, [allow_booker_changes: false], query) =~ @change
    end
  end

  # The confirmation a visitor reaches by booking the host's one meeting
  # type, with `settings` changed on it first.
  defp confirmation(conn, %{user: user, profile: profile}, settings, query \\ "") do
    if settings != [],
      do: MeetingTypeSchema |> where(user_id: ^user.id) |> Repo.update_all(set: settings)

    {:ok, view, _html} = live(conn, "/#{profile.username}#{query}")
    BookingDriver.book(view)
    assert has_element?(view, "[data-testid='confirmation-heading']")
    render(view)
  end
end
