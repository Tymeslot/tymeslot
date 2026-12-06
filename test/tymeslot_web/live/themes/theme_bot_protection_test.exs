defmodule TymeslotWeb.Live.Themes.ThemeBotProtectionTest do
  @moduledoc """
  A visitor books on every registered theme under each bot-protection
  provider: the page carries the markup the provider needs, and a booking
  submitted with what the provider's browser code adds is confirmed. On the
  shipped themes, the refusals: ALTCHA without a payload and with a replayed
  one, and a reCAPTCHA token Google rejects.
  """
  use TymeslotWeb.LiveCase, async: false

  @moduletag :themes
  @moduletag :bookings
  @moduletag :security
  @moduletag sync: [:app_env, :system_env]

  import Mox
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.TestHelpers.Eventually
  import Tymeslot.Test.CaptchaTestHelpers

  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.AltchaHelpers
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.ThemeTestMatrix

  @timezone "Etc/UTC"
  @unavailable "Security verification is currently unavailable"
  @failed "Security verification failed"

  setup :verify_on_exit!

  # The sync modules' setup clears the rate limiter before each test
  # (`DataCase.reset_stateful_components/1`), so every booking here starts
  # from an empty bucket for the test IP.
  setup tags do
    Mox.set_mox_from_context(tags)
    AvailabilityCache.clear_all()
    TestMocks.setup_email_mocks()
    TestMocks.setup_subscription_mocks()

    Tymeslot.CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _user_id -> {:error, :no_integration} end)

    :ok
  end

  for theme <- ThemeTestMatrix.registered(), provider <- [:none, :recaptcha, :altcha] do
    @theme theme
    @provider provider

    @tag :capture_log
    test "#{theme.slug}: a visitor books with bot protection #{provider}", %{conn: conn} do
      use_provider(@provider)
      if @provider == :recaptcha, do: expect_recaptcha_pass()

      %{user: user, profile: profile} =
        seed_booking_account(@theme.id, "protected-#{@theme.slug}-#{@provider}", @timezone)

      view = open(conn, profile)

      assert_markup(BookingDriver.book(view, until: :attendee), @provider)

      BookingDriver.submit(view, %{name: "Ada Lovelace", email: "ada@example.com"},
        captcha: booking_captcha_params(@provider)
      )

      BookingDriver.await_confirmation(view)

      assert Repo.aggregate(MeetingSchema, :count, :id) == 1
      assert Repo.get_by!(MeetingSchema, organizer_user_id: user.id).status == :confirmed
    end
  end

  for theme <- ThemeTestMatrix.all() do
    @theme theme

    @tag :capture_log
    test "#{theme.slug}: ALTCHA refuses a booking without a payload", %{conn: conn} do
      use_provider(:altcha)
      %{profile: profile} = seed_booking_account(@theme.id, "nopayload-#{@theme.slug}", @timezone)

      view = open(conn, profile)
      BookingDriver.book(view, until: :submitted)

      eventually(fn -> assert render(view) =~ @unavailable end)
      assert Repo.aggregate(MeetingSchema, :count, :id) == 0
    end

    @tag :capture_log
    test "#{theme.slug}: ALTCHA refuses a replayed payload", %{conn: conn} do
      use_provider(:altcha)
      %{profile: profile} = seed_booking_account(@theme.id, "replay-#{@theme.slug}", @timezone)
      captcha = %{"altcha" => AltchaHelpers.solved_payload()}

      view = open(conn, profile)
      BookingDriver.book(view, captcha: captcha)
      assert Repo.aggregate(MeetingSchema, :count, :id) == 1

      BookingDriver.restart(view)

      BookingDriver.book(view,
        until: :submitted,
        captcha: captcha,
        attendee: %{name: "Second Visitor", email: "second-#{@theme.slug}@example.com"}
      )

      eventually(fn -> assert render(view) =~ @failed end)
      assert Repo.aggregate(MeetingSchema, :count, :id) == 1
    end

    @tag :capture_log
    test "#{theme.slug}: reCAPTCHA refuses a token Google rejects", %{conn: conn} do
      use_provider(:recaptcha)
      expect_recaptcha_reject()
      %{profile: profile} = seed_booking_account(@theme.id, "rejected-#{@theme.slug}", @timezone)

      view = open(conn, profile)

      BookingDriver.book(view,
        until: :submitted,
        captcha: booking_captcha_params(:recaptcha)
      )

      eventually(fn -> assert render(view) =~ @failed end)
      assert Repo.aggregate(MeetingSchema, :count, :id) == 0
    end
  end

  # The ALTCHA widget's script and its proof-of-work worker are same-origin
  # files, so the policy needs no third-party origin and no `blob:` for them.
  # With no worker-src or child-src directive, a worker falls back to
  # script-src. The browser suite (`bot_protection_booking_test.exs`) books
  # under this same policy.
  test "an ALTCHA booking page is served under a same-origin script policy", %{conn: conn} do
    use_provider(:altcha)
    theme = hd(ThemeTestMatrix.all())
    %{profile: profile} = seed_booking_account(theme.id, "csp-#{theme.slug}", @timezone)

    conn = get(conn, "/#{profile.username}")

    # The form, and with it the widget, mounts later in the walk; this is
    # the page whose policy it runs under.
    assert html_response(conn, 200)
    assert [policy] = get_resp_header(conn, "content-security-policy")
    directives = String.split(policy, "; ")

    assert "default-src 'self'" in directives
    assert Enum.any?(directives, &(&1 =~ ~r/\Ascript-src 'self' 'nonce-[^' ]+'\z/))
    refute Enum.any?(directives, &String.starts_with?(&1, ["worker-src", "child-src"]))
  end

  defp assert_markup(html, :altcha) do
    assert html =~ "<altcha-widget"
    refute html =~ "recaptcha-notice"
    refute html =~ "g-recaptcha-response"

    # The check sits directly above the action row: the next element is the
    # submit, or the row that holds it.
    doc = Floki.parse_document!(html)

    assert [_submit] =
             Floki.find(
               doc,
               "#booking-altcha + [data-intent='submit'], #booking-altcha + * [data-intent='submit']"
             )
  end

  defp assert_markup(html, :recaptcha) do
    assert html =~ ~s(name="booking[g-recaptcha-response]")
    assert html =~ "recaptcha-notice"
    refute html =~ "<altcha-widget"
  end

  defp assert_markup(html, :none) do
    refute html =~ "<altcha-widget"
    refute html =~ "recaptcha-notice"
    refute html =~ "g-recaptcha-response"
  end

  defp open(conn, profile) do
    {:ok, view, _html} = live(conn, "/#{profile.username}?timezone=#{@timezone}")
    view
  end
end
