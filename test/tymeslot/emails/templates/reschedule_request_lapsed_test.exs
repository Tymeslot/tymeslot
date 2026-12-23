defmodule Tymeslot.Emails.Templates.RescheduleRequestLapsedTest do
  @moduledoc """
  Where the lapsed-request email sends an attendee to book again: a page that
  offers the meeting they had.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails

  import Tymeslot.Factory

  alias Tymeslot.BookingPages
  alias Tymeslot.Emails.Templates.RescheduleRequestLapsed
  alias Tymeslot.Utils.UrlBuilder

  setup do
    user = insert(:user)
    username = "lapsed-#{System.unique_integer([:positive])}"
    profile = insert(:profile, user: user, username: username)
    %{user: user, profile: profile, main_page: "/" <> username}
  end

  test "the extra booking page the meeting was booked through", context do
    %{user: user, profile: profile, main_page: main_page} = context
    page = insert(:booking_page, profile: profile, slug: "audits")
    type = insert(:meeting_type, user: user, name: "ISO audit")
    :ok = BookingPages.set_meeting_type(page, type.id, true)

    meeting = meeting(user, meeting_type_id: type.id, booking_page_id: page.id)

    assert_books_again_at(meeting, main_page <> "/audits")
  end

  test "a private type's own address, when booked through its direct link", context do
    %{user: user, main_page: main_page} = context
    type = insert(:meeting_type, user: user, name: "Quiet chat", is_private: true)

    assert_books_again_at(meeting(user, meeting_type_id: type.id), main_page <> "/quiet-chat")
  end

  test "the main page for a type the host's page lists", context do
    %{user: user, main_page: main_page} = context
    type = insert(:meeting_type, user: user, name: "Intro")

    assert_books_again_at(meeting(user, meeting_type_id: type.id), main_page)
  end

  test "the main page for a private type its own address would refuse", context do
    %{user: user, main_page: main_page} = context

    closed = [[invitation_only: true], [is_active: false], [is_archived: true]]

    for {attrs, day} <- Enum.with_index(closed) do
      type = insert(:meeting_type, [user: user, name: "Closed #{day}", is_private: true] ++ attrs)
      # A host's meetings may not share a time.
      start_time = DateTime.add(~U[2027-03-18 14:00:00Z], day, :day)

      meeting = meeting(user, meeting_type_id: type.id, start_time: start_time)
      assert_books_again_at(meeting, main_page)
    end
  end

  test "the application's root for a host without a username" do
    user = insert(:user)
    insert(:profile, user: user, username: nil)
    type = insert(:meeting_type, user: user, name: "Quiet chat", is_private: true)

    assert_books_again_at(meeting(user, meeting_type_id: type.id), "")
  end

  defp meeting(user, attrs) do
    start_time = Keyword.get(attrs, :start_time, ~U[2027-03-17 14:00:00Z])

    insert(
      :meeting,
      Keyword.merge(attrs,
        organizer_user_id: user.id,
        start_time: start_time,
        end_time: DateTime.add(start_time, 1, :hour)
      )
    )
  end

  defp assert_books_again_at(meeting, path) do
    email = RescheduleRequestLapsed.render(meeting)
    url = UrlBuilder.base_url() <> path

    assert [_line, ^url] = Regex.run(~r/^Book a new time: (\S+)$/m, email.text_body)
    assert email.html_body =~ ~s(href="#{url}")
  end
end
