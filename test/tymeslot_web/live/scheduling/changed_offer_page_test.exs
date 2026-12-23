defmodule TymeslotWeb.Scheduling.ChangedOfferPageTest do
  @moduledoc """
  A booking page left open while its host changes how the meeting type's
  dates are booked: together as a package, or each on its own. The page hears
  nothing of the change, so its next submission is refused, and it shows what
  the type now is.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :live

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.Factory
  import Tymeslot.PackageTestHelpers

  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.ThemeTestMatrix

  @form "form[data-fact='attendee']"
  @attendee %{name: "Ada Guest", email: "ada@example.com", message: "See you there"}
  @package_dates "[data-testid='package-date']"

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()

    %{user: insert(:user)}
  end

  defp setup_type(user, theme, mode) do
    profile =
      insert(:profile,
        user: user,
        username: "changed-#{theme}-#{System.unique_integer([:positive])}",
        booking_theme: theme,
        timezone: "Etc/UTC"
      )

    insert(:calendar_integration, user: user, is_active: true)
    type = package_type(%{user: user}, series_mode: mode)
    for days <- [5, 12], do: plan!(type, at(days))

    %{profile: profile, type: type}
  end

  defp open(profile) do
    {:ok, view, _html} =
      live(build_conn(), "/#{profile.username}/pottery-course?timezone=Etc/UTC")

    view
  end

  defp book_as(type, mode) do
    {:ok, changed} = MeetingTypes.update_meeting_type(type, %{series_mode: mode})
    changed
  end

  defp iso(days), do: days |> at() |> DateTime.to_date() |> Date.to_iso8601()

  defp seats(user) do
    Repo.all(
      from(p in ParticipantSchema,
        join: m in assoc(p, :meeting),
        where: m.organizer_user_id == ^user.id,
        order_by: m.start_time,
        select: m.start_time
      )
    )
  end

  # On from the moment the page came back to: a paged journey's way on, which
  # the driver's own `continue/1` would take for the move back, or nothing
  # where the page moves on by itself.
  defp move_on(view) do
    unless has_element?(view, @form),
      do: view |> element("[data-intent='continue']") |> render_click()

    wait_until(fn -> has_element?(view, @form) end)
  end

  defp assert_typed_kept(view) do
    assert has_element?(view, "#{@form} input[value='#{@attendee.name}']")
    assert has_element?(view, "#{@form} input[value='#{@attendee.email}']")
  end

  for %{id: theme, name: name} <- ThemeTestMatrix.all() do
    describe name do
      @tag :capture_log
      test "a package whose dates are now booked singly goes back to choosing one", %{
        user: user
      } do
        %{profile: profile, type: type} = setup_type(user, unquote(theme), :package)
        view = open(profile)
        BookingDriver.book(view, until: :attendee)
        book_as(type, nil)

        page = BookingDriver.submit(view, @attendee)

        assert page =~
                 "This meeting type is no longer booked as a package. Please choose a date and time."

        refute has_element?(view, @package_dates)
        refute has_element?(view, @form)
        assert seats(user) == []

        BookingDriver.pick_first_slot(view, on: iso(12))
        move_on(view)
        assert_typed_kept(view)
        BookingDriver.submit(view)
        BookingDriver.await_confirmation(view)
        assert seats(user) == [at(12)]
      end

      @tag :capture_log
      test "a single date now sold in a package goes back to all of its dates", %{user: user} do
        %{profile: profile, type: type} = setup_type(user, unquote(theme), nil)
        view = open(profile)
        BookingDriver.pick_first_slot(view, on: iso(12))
        move_on(view)
        book_as(type, :package)

        page = BookingDriver.submit(view, @attendee)

        assert page =~
                 "The dates of this meeting type are now booked together, as one package."

        assert has_element?(view, "#{@package_dates}:nth-child(2)")
        refute has_element?(view, "[data-fact='date'], [data-fact='time'], [data-fact='slot']")
        assert has_element?(view, "[data-testid='package'][phx-mounted*='focus']")
        assert seats(user) == []

        move_on(view)
        assert_typed_kept(view)
        BookingDriver.submit(view)
        BookingDriver.await_confirmation(view)
        assert seats(user) == [at(5), at(12)]
      end
    end
  end

  @tag :capture_log
  test "sessions picked freely, now sold as a package, give way to its dates", %{user: user} do
    %{profile: profile, type: type} = setup_type(user, "1", nil)

    {:ok, type} =
      MeetingTypes.update_meeting_type(type, %{
        series_mode: :flexible,
        series_min_occurrences: 2,
        series_max_occurrences: 4,
        series_required: false
      })

    view = open(profile)
    BookingDriver.pick_first_slot(view, on: iso(5))
    view |> element("[data-intent='continue']") |> render_click()
    assert has_element?(view, "[data-moment='series']")
    book_as(type, :package)
    send(view.pid, {:step_event, :series, :series_single, nil})
    render(view)
    move_on(view)

    page = BookingDriver.submit(view, @attendee)

    assert page =~ "now booked together, as one package"
    assert has_element?(view, "#{@package_dates}:nth-child(2)")
    move_on(view)
    BookingDriver.submit(view)
    BookingDriver.await_confirmation(view)
    assert seats(user) == [at(5), at(12)]
  end
end
