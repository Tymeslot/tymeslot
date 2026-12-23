defmodule TymeslotWeb.Journeys.PackageBookingJourneyTest do
  @moduledoc """
  A paid package as its booker meets it: one checkout for the whole package,
  opened from the booking page, the page Stripe returns them to with every
  date on it, and their package's own page, where the dates still to come
  are only cancelled together.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :payments
  @moduletag :bookings
  @moduletag :scheduling
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.PackageTestHelpers
  import Tymeslot.PaidPackageTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.PaidSeriesTestHelpers, as: Paid
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.ThemeTestMatrix

  @nbsp <<0xA0::utf8>>
  @row "[data-testid='series-booked-session']"
  @attendee %{name: "Ada Guest", email: "ada@example.com", message: ""}

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    with_scoped_config(:tymeslot, meeting_payments_enabled: true)
    TestMocks.setup_all_mocks()

    Tymeslot.CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _context -> {:error, :no_integration} end)

    Paid.stub_charge_backfill()

    # Moving a date releases the checkout held on the package.
    StripeStub.stub(:expire_checkout_session, fn %{path: path} ->
      id = path |> String.split("/") |> Enum.at(-2)
      StripeFixtures.object("checkout_session_payment", %{"id" => id, "status" => "expired"})
    end)

    :ok
  end

  # The package's series, the only one its test books.
  defp series!(type), do: Repo.get_by!(SeriesSchema, meeting_type_id: type.id)

  defp published(theme, attrs \\ []) do
    package = paid_package(attrs)

    profile =
      ProfileSchema
      |> Repo.get_by!(user_id: package.host.user.id)
      |> Changeset.change(booking_theme: theme, timezone: "Etc/UTC")
      |> Repo.update!()

    insert(:calendar_integration, user: package.host.user, is_active: true)
    Map.put(package, :profile, profile)
  end

  defp open_package(profile) do
    {:ok, view, _html} =
      live(build_conn(), "/#{profile.username}/pottery-course?timezone=Etc/UTC")

    wait_until(fn -> has_element?(view, "[data-testid='package']") end)
    view
  end

  defp return_page(slug, lead) do
    [%{provider_checkout_id: session}] = Repo.all(BookingPaymentSchema)

    live(
      build_conn(),
      "/themes/#{slug}/payment-processing/seat/#{lead.id}?session_id=#{session}"
    )
  end

  for %{id: theme, name: name, slug: slug} <- ThemeTestMatrix.all() do
    describe name do
      @tag :capture_log
      test "opens one checkout for the price of the whole package", %{} do
        %{profile: profile, type: type} = published(unquote(theme))
        view = open_package(profile)

        assert has_element?(view, "[data-testid='package-price']", "€100.01 for all 4 dates")
        refute render(view) =~ "per person"

        # One expectation: a second checkout would raise.
        :ok = Paid.expect_checkout()
        BookingDriver.book(view, until: :attendee)

        view
        |> form("form[data-fact='attendee']", %{
          "booking" => %{"name" => "Ada Guest", "email" => "ada@example.com"}
        })
        |> render_submit()

        {url, _flash} = assert_redirect(view, 5_000)

        assert url =~ "checkout.stripe.com"
        assert [%{amount_cents: 10_001}] = Repo.all(BookingPaymentSchema)
        assert length(package_holds(series!(type).id)) == 4
      end

      @tag :capture_log
      test "the return page lists every date once paid", %{} do
        %{type: type} = published(unquote(theme))
        lead = hold_package!(type)
        {:ok, view, _html} = return_page(unquote(slug), lead)
        refute has_element?(view, @row)

        :ok = pay_package(lead)

        wait_until(fn -> has_element?(view, @row) end)
        page = render(view)
        assert page =~ "your package of 4 dates is confirmed"
        assert length(Floki.find(Floki.parse_document!(page), @row)) == 4
        assert has_element?(view, "#{@row}:first-child", "10:00 AM#{@nbsp}– 11:00 AM")
        refute visible_text(page) =~ ~r/session|series/i
      end

      @tag :capture_log
      test "the package's page cancels only all remaining dates", %{} do
        %{profile: profile, type: type} = published(unquote(theme), payment_required: false)
        {:ok, _booked} = book_package(type, package_starts(), %{})
        series = series!(type)
        {:ok, view, html} = live(build_conn(), "/#{profile.username}/series/#{series.uid}")

        assert has_element?(
                 view,
                 "[data-testid='series-page-title']",
                 "Pottery course: a package of 4 dates with"
               )

        assert has_element?(
                 view,
                 "[data-testid='series-session']:first-child",
                 "10:00 AM#{@nbsp}– 11:00 AM"
               )

        refute has_element?(view, "[data-testid='series-session-cancel']")
        refute has_element?(view, "[data-testid='series-session-reschedule']")
        refute visible_text(html) =~ ~r/session|series/i

        view
        |> element("[data-testid='series-cancel-all']", "Cancel all remaining dates")
        |> render_click()

        assert has_element?(
                 view,
                 "[data-testid='series-confirm']",
                 "all 4 upcoming dates of your package"
               )

        assert has_element?(view, "[data-testid='series-keep']", "Keep my package")

        html = view |> element("[data-testid='series-cancel-all-confirm']") |> render_click()
        assert html =~ "The remaining dates of your package are cancelled"

        assert has_element?(
                 view,
                 "[data-testid='series-nothing-left']",
                 "No date of this package"
               )

        assert Enum.reject(package_seats(series.id), & &1.cancelled_at) == []
      end
    end
  end

  @tag :capture_log
  test "a lapsed or moved package says so, in dates" do
    %{type: type, host: host, dates: [first | _rest]} = published("1")
    lead = hold_package!(type)
    {:ok, view, _html} = return_page("quill", lead)
    {:ok, _moved} = PlannedSessions.move(first, host.user.id, at(6), nil)

    wait_until(fn -> render(view) =~ "Your package is no longer reserved" end)
    assert render(view) =~ "A date of this package was moved"
    refute visible_text(render(view)) =~ "session"
  end

  @tag :capture_log
  test "an embedded page waiting for the payment confirms every date" do
    %{profile: profile, type: type} = published("1")

    {:ok, _profile} = Profiles.update_allowed_embed_domains(profile, ["example.com"])
    conn = put_req_header(build_conn(), "referer", "https://example.com/page")

    {:ok, view, _html} =
      live(conn, "/#{profile.username}/pottery-course?timezone=Etc/UTC&embed=1")

    wait_until(fn -> has_element?(view, "[data-testid='package']") end)
    :ok = Paid.expect_checkout()
    BookingDriver.book(view, attendee: @attendee, until: :submitted)
    [lead | _rest] = package_holds(series!(type).id)

    :ok = pay_package(lead)

    wait_until(fn -> has_element?(view, @row) end)
    assert length(Floki.find(Floki.parse_document!(render(view)), @row)) == 4
    assert render(view) =~ "Your package of 4 dates is booked"
  end

  defp visible_text(html) do
    html
    |> Floki.parse_document!()
    |> Floki.filter_out("script")
    |> Floki.filter_out("style")
    |> Floki.find("section, header, .manage-page__header, .manage-page__actions, [role='status']")
    |> Floki.text(sep: " ")
  end
end
