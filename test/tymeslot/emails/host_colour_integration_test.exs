defmodule Tymeslot.Emails.HostColourIntegrationTest do
  @moduledoc """
  A host's custom booking-page colour in the emails guests and the host get:
  booked, rendered by the email job and read as delivered. Account mail and
  the amber and rose notices keep their own colours.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Create
  alias Tymeslot.BookingSeries
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Emails.Shared.Styles.BrandPalette
  alias Tymeslot.Emails.Shared.Styles.Tokens
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker

  @instance_accent "#2563eb"
  @host_colour "#7c3aed"
  @page_colour "#15803d"

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user, _from, _to -> {:ok, []} end)

    with_scoped_config(:tymeslot, :email_service_module, EmailService)
    with_scoped_config(:tymeslot, :email_brand_accent, @instance_accent)

    host =
      create_always_bookable_profile(timezone: "Etc/UTC", profile: %{booking_theme: "1"})

    insert(:theme_customization,
      profile: host.profile,
      theme_id: "1",
      custom_palette_seed: @host_colour
    )

    %{host: host}
  end

  defp book(host, type, params \\ %{}) do
    assert {:ok, meeting} =
             %{
               date: Date.add(Date.utc_today(), 3),
               time: "14:00",
               duration: "30min",
               user_timezone: "Etc/UTC",
               organizer_user_id: host.user.id,
               meeting_type_id: type.id
             }
             |> Map.merge(params)
             |> Create.execute(%{
               "name" => "Ada Lovelace",
               "email" => "ada@example.com",
               "message" => ""
             })

    meeting
  end

  defp booking_page(host) do
    page = insert(:booking_page, profile: host.profile, booking_theme: "2")

    insert(:theme_customization,
      profile: host.profile,
      booking_page_id: page.id,
      theme_id: "2",
      custom_palette_seed: @page_colour
    )

    page
  end

  defp deliver(action, meeting) do
    assert :ok =
             perform_job(EmailWorker, %{"action" => action, "meeting_id" => meeting.id})

    sent_emails()
  end

  defp sent_emails(acc \\ []) do
    receive do
      {:email, email} -> sent_emails([email | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The colour of the band that heads the email, as delivered.
  defp band_colour(email) do
    assert [_div, colour] =
             Regex.run(
               ~r/<div class="stage-band" style="[^"]*background-color:(#[0-9a-f]{6})/,
               email.html_body
             )

    colour
  end

  defp band(seed), do: BrandPalette.derive(seed).deep

  test "a confirmation is drawn in the host's colour for both parties", %{host: host} do
    type = insert(:meeting_type, user: host.user, duration_minutes: 30)
    emails = deliver("send_confirmation_emails", book(host, type))

    assert Enum.map(emails, &band_colour/1) == [band(@host_colour), band(@host_colour)]
    # The stylesheet (links, dark mode) follows it too.
    assert Enum.filter(emails, &(&1.html_body =~ band(@instance_accent))) == []
  end

  test "a booking made through a booking page takes that page's colour", %{host: host} do
    type = insert(:meeting_type, user: host.user, duration_minutes: 30)
    page = booking_page(host)
    emails = deliver("send_confirmation_emails", book(host, type, %{booking_page_id: page.id}))

    assert Enum.map(emails, &band_colour/1) == [band(@page_colour), band(@page_colour)]
  end

  test "a series confirmation takes the colour of the page it was booked through", %{host: host} do
    page = booking_page(host)

    type =
      insert(:meeting_type,
        user: host.user,
        duration_minutes: 30,
        series_mode: :recurring,
        series_frequency: :weekly,
        series_interval: 1,
        series_min_occurrences: 2,
        series_max_occurrences: 4
      )

    first_start = Date.utc_today() |> Date.add(7) |> DateTime.new!(~T[10:00:00], "Etc/UTC")

    assert {:ok, _booked} =
             BookingSeries.book(
               %{
                 duration: 30,
                 user_timezone: "Etc/UTC",
                 organizer_user_id: host.user.id,
                 meeting_type_id: type.id,
                 booking_page_id: page.id,
                 series: %{mode: :recurring, first_start: first_start, count: 2}
               },
               %{"name" => "Ada Lovelace", "email" => "ada@example.com", "message" => ""}
             )

    Oban.drain_queue(queue: :emails, with_recursion: true)
    emails = sent_emails()

    assert Enum.map(emails, &band_colour/1) == [band(@page_colour), band(@page_colour)]
  end

  test "a cancellation keeps its rose band", %{host: host} do
    type = insert(:meeting_type, user: host.user, duration_minutes: 30)
    assert {:ok, cancelled} = host |> book(type) |> Cancel.execute()
    emails = deliver("send_cancellation_emails", cancelled)

    rose = Tokens.intent(:cancelled).band_color
    assert Enum.map(emails, &band_colour/1) == [rose, rose]
  end

  test "a dashboard event's invitation is drawn in the host's colour", %{host: host} do
    details = build_invitation_details(%{organizer_user_id: host.user.id})

    Delivery.allow_outside_job(fn ->
      assert {:ok, _response} = EmailService.send_calendar_invitation("ada@example.com", details)
    end)

    assert [email] = sent_emails()
    assert band_colour(email) == band(@host_colour)
  end

  test "the host's account mail keeps the instance's accent", %{host: host} do
    user = Repo.preload(host.user, :profile)

    Delivery.allow_outside_job(fn ->
      assert {:ok, _response} =
               EmailService.send_email_verification(user, "https://example.com/verify")
    end)

    assert [email] = sent_emails()
    assert band_colour(email) == band(@instance_accent)
    refute email.html_body =~ band(@host_colour)
  end
end
