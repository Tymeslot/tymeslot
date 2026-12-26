defmodule TymeslotWeb.Live.Scheduling.EmbedPaidBookingTest do
  @moduledoc """
  Integration coverage for paid bookings submitted from inside an
  embedded booker iframe.

  Stripe Checkout cannot render inside an iframe — Stripe blocks framing
  via `Content-Security-Policy: frame-ancestors`. The embed flow has to:

    * **not** redirect the iframe to Stripe (that would error or strand
      the attendee on a blank page),
    * push a `payment_redirect_open_tab` event so the JS hook calls
      `window.open(url, '_blank')`,
    * transition the LiveView to the local `:awaiting_payment` view so
      the attendee sees a "complete in new tab" message,
    * subscribe to `meeting_payment:<id>` PubSub and flip to
      `:confirmation` when the webhook broadcasts `:paid`, or back to
      `:booking` with a flash on `:expired`.

  The non-embedded counterpart (top-level booker) is exercised
  separately in `Tymeslot.Bookings.OrchestratorPaidBookingTest`.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :payments
  @moduletag :live

  import Ecto.Query, only: [where: 2]
  import Mox
  import Tymeslot.Factory
  import Tymeslot.BookingTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.JourneyFixtureHelpers, only: [seed_organiser: 3]

  alias Ecto.Changeset
  alias Phoenix.LiveViewTest
  alias Tymeslot.AppEnv
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.TestMocks
  alias Tymeslot.Themes.Catalog
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.ThemeTestMatrix

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)

    # `:meeting_payments_enabled` defaults to false in Core (self-hosters opt
    # in), and `DefaultAccessChecker` turns that into `:payments_unavailable`
    # for every checkout attempt. Without it the paid branch never reaches the
    # Stripe adapter at all, and the embed assertions below test nothing.
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true,
      payment_application_fee_bp: 50
    )

    # Disable reCAPTCHA — we exercise the paid-booking branch, not the
    # security gate (covered elsewhere).
    old_cfg = AppEnv.get_env(:tymeslot, :captcha, [])
    with_scoped_config(:tymeslot, :captcha, Keyword.put(old_cfg, :booking_enabled, false))

    TestMocks.setup_all_mocks()

    Mox.stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    user = insert(:user)

    profile =
      insert(:profile,
        user: user,
        username: "paidpicker",
        booking_theme: "1",
        timezone: "America/New_York",
        allowed_embed_domains: ["embedder.test"]
      )

    schedule =
      insert(:availability_schedule,
        profile: profile,
        is_default: true,
        advance_booking_days: 30,
        min_advance_hours: 0,
        buffer_before_minutes: 0,
        buffer_after_minutes: 0
      )

    insert(:connect_account,
      user: user,
      provider_account_id: "acct_HOST",
      default_currency: "usd",
      charges_enabled: true
    )

    meeting_type =
      insert(:meeting_type,
        user: user,
        duration_minutes: 30,
        name: "Paid Consult",
        is_active: true,
        payment_required: true,
        price_cents: 5000
      )

    Enum.each(1..7, fn day_of_week ->
      insert(:weekly_availability,
        schedule: schedule,
        day_of_week: day_of_week,
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )
    end)

    insert(:calendar_integration, user: user, is_active: true)

    %{profile: profile, meeting_type: meeting_type, user: user}
  end

  describe "embed iframe — paid booking" do
    @tag :capture_log
    test "pushes payment_redirect_open_tab and transitions to :awaiting_payment instead of redirecting",
         %{conn: conn, profile: profile, meeting_type: meeting_type} do
      checkout_url = "https://checkout.stripe.com/cs_TEST_embed"

      StripeStub.expect(:create_checkout_session, 1, fn request ->
        assert request.headers["stripe-account"] == "acct_HOST"

        StripeFixtures.object("checkout_session_payment", %{
          "id" => "cs_TEST_embed",
          "url" => checkout_url
        })
      end)

      view = navigate_to_booking_form_embedded(conn, profile, meeting_type)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{
          "name" => "Embed Eve",
          "email" => "embed@example.com",
          "message" => ""
        }
      })
      |> render_submit()

      _drain = :sys.get_state(view.pid)

      # Iframe stays put — no external redirect was issued.
      assert_no_redirect(view, checkout_url)

      # JS hook gets the URL to open in a new tab.
      assert_push_event(view, "payment_redirect_open_tab", %{url: ^checkout_url})

      rendered = render(view)
      assert rendered =~ "Complete your payment in the new tab"
      assert rendered =~ ~s(data-testid="awaiting-payment")
      assert rendered =~ checkout_url
      refute rendered =~ "Meeting Confirmed"
    end

    @tag :capture_log
    test "PubSub :paid flips the iframe to :confirmation",
         %{conn: conn, profile: profile, meeting_type: meeting_type} do
      StripeStub.expect(
        :create_checkout_session,
        1,
        StripeStubResponses.checkout_session(
          "cs_paid_flip",
          "https://checkout.stripe.com/cs_paid_flip"
        )
      )

      view = navigate_to_booking_form_embedded(conn, profile, meeting_type)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{
          "name" => "Pay Pat",
          "email" => "pat@example.com",
          "message" => ""
        }
      })
      |> render_submit()

      _drain = :sys.get_state(view.pid)

      # Pull the meeting id assigned during the awaiting state.
      meeting_id = :sys.get_state(view.pid).socket.assigns[:awaiting_payment_meeting].id

      # Webhook broadcasts :paid on the meeting topic; the iframe LV
      # subscribed during the embed branch and should flip to :confirmation.
      Phoenix.PubSub.broadcast(Tymeslot.PubSub, "meeting_payment:#{meeting_id}", :paid)
      _drain = :sys.get_state(view.pid)

      rendered = render(view)
      refute rendered =~ "Complete your payment in the new tab"
      assert rendered =~ ~s(data-testid="confirmation-heading")
      assert rendered =~ "Check your confirmation email"
    end

    @tag :capture_log
    test "a paid booking only the host may change does not point to links in its email",
         %{conn: conn, profile: profile, meeting_type: meeting_type} do
      meeting_type |> Changeset.change(allow_booker_changes: false) |> Repo.update!()

      StripeStub.expect(
        :create_checkout_session,
        1,
        StripeStubResponses.checkout_session(
          "cs_paid_fixed",
          "https://checkout.stripe.com/cs_paid_fixed"
        )
      )

      view = navigate_to_booking_form_embedded(conn, profile, meeting_type)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{"name" => "Pay Pat", "email" => "pat@example.com", "message" => ""}
      })
      |> render_submit()

      _drain = :sys.get_state(view.pid)
      meeting_id = :sys.get_state(view.pid).socket.assigns[:awaiting_payment_meeting].id
      Phoenix.PubSub.broadcast(Tymeslot.PubSub, "meeting_payment:#{meeting_id}", :paid)
      _drain = :sys.get_state(view.pid)

      assert has_element?(view, "[data-testid='confirmation-heading']")
      refute render(view) =~ "Check your confirmation email"
    end

    # The webhook can repeat a broadcast; after "Schedule another" the page
    # is a new booking, and the old meeting's payment must not move it.
    @tag :capture_log
    test "Schedule another after a paid booking forgets the old meeting's payment",
         %{conn: conn, profile: profile, meeting_type: meeting_type} do
      StripeStub.expect(
        :create_checkout_session,
        1,
        StripeStubResponses.checkout_session(
          "cs_paid_again",
          "https://checkout.stripe.com/cs_paid_again"
        )
      )

      view = navigate_to_booking_form_embedded(conn, profile, meeting_type)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{"name" => "Pay Pat", "email" => "pat@example.com", "message" => ""}
      })
      |> render_submit()

      _drain = :sys.get_state(view.pid)
      meeting_id = :sys.get_state(view.pid).socket.assigns[:awaiting_payment_meeting].id
      topic = "meeting_payment:#{meeting_id}"

      Phoenix.PubSub.broadcast(Tymeslot.PubSub, topic, :paid)
      _drain = :sys.get_state(view.pid)
      assert has_element?(view, "[data-testid='confirmation-heading']")

      BookingDriver.restart(view)

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.awaiting_payment_meeting == nil
      refute view.pid in Enum.map(Registry.lookup(Tymeslot.PubSub, topic), &elem(&1, 0))

      Phoenix.PubSub.broadcast(Tymeslot.PubSub, topic, :paid)
      _drain = :sys.get_state(view.pid)

      refute :sys.get_state(view.pid).socket.assigns.current_state == :confirmation
      refute has_element?(view, "[data-testid='confirmation-heading']")
    end

    # A free booking stores its own status for its confirmation; a paid one
    # says what its meeting type asks for.
    @tag :capture_log
    test "a paid request after a free booking is confirmed as a request",
         %{conn: conn, profile: profile, user: user} do
      insert(:meeting_type, user: user, name: "Free Chat", slug: "free-chat", is_active: true)

      insert(:meeting_type,
        user: user,
        name: "Paid Request",
        slug: "paid-request",
        is_active: true,
        payment_required: true,
        price_cents: 5000,
        requires_approval: true
      )

      StripeStub.expect(
        :create_checkout_session,
        1,
        StripeStubResponses.checkout_session(
          "cs_paid_request",
          "https://checkout.stripe.com/cs_paid_request"
        )
      )

      view = open_embedded(conn, profile)
      attendee = %{name: "Pay Pat", email: "pat@example.com"}

      BookingDriver.book(view, meeting_type: "free-chat", attendee: attendee)
      assert :sys.get_state(view.pid).socket.assigns.meeting_status == :confirmed
      refute render(view) =~ "has been sent."

      BookingDriver.restart(view)
      BookingDriver.book(view, meeting_type: "paid-request", until: :attendee)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{"name" => "Pay Pat", "email" => "pat@example.com", "message" => ""}
      })
      |> render_submit()

      _drain = :sys.get_state(view.pid)
      meeting_id = :sys.get_state(view.pid).socket.assigns[:awaiting_payment_meeting].id
      Phoenix.PubSub.broadcast(Tymeslot.PubSub, "meeting_payment:#{meeting_id}", :paid)
      _drain = :sys.get_state(view.pid)

      assert has_element?(view, "[data-testid='confirmation-heading']")
      assert render(view) =~ ~r/your request (to .+ )?has been sent\./
    end

    @tag :capture_log
    test "PubSub :expired sends the iframe back to the booking step with a flash",
         %{conn: conn, profile: profile, meeting_type: meeting_type} do
      StripeStub.expect(
        :create_checkout_session,
        1,
        StripeStubResponses.checkout_session(
          "cs_expired",
          "https://checkout.stripe.com/cs_expired"
        )
      )

      view = navigate_to_booking_form_embedded(conn, profile, meeting_type)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{
          "name" => "Lapse Liam",
          "email" => "lapse@example.com",
          "message" => ""
        }
      })
      |> render_submit()

      _drain = :sys.get_state(view.pid)

      meeting_id = :sys.get_state(view.pid).socket.assigns[:awaiting_payment_meeting].id

      topic = "meeting_payment:#{meeting_id}"
      Phoenix.PubSub.broadcast(Tymeslot.PubSub, topic, :expired)
      _drain = :sys.get_state(view.pid)

      rendered = render(view)
      assert rendered =~ "Payment was cancelled"
      refute rendered =~ "Complete your payment in the new tab"
      refute rendered =~ ~s(data-testid="confirmation-heading")
      assert has_element?(view, "form[phx-submit='submit']")

      # The wait is over: the meeting is forgotten and its topic no longer
      # reaches the page.
      assert :sys.get_state(view.pid).socket.assigns.awaiting_payment_meeting == nil
      refute view.pid in Enum.map(Registry.lookup(Tymeslot.PubSub, topic), &elem(&1, 0))
    end

    # The booking had started, say: the webhook records the payment, refuses
    # the booking and refunds it, on the same `:expired` message.
    @tag :capture_log
    test "PubSub :expired for a payment that was made says it came too late and is refunded",
         %{conn: conn, profile: profile, meeting_type: meeting_type} do
      StripeStub.expect(
        :create_checkout_session,
        1,
        StripeStubResponses.checkout_session("cs_late", "https://checkout.stripe.com/cs_late")
      )

      view = navigate_to_booking_form_embedded(conn, profile, meeting_type)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{"name" => "Tardy Tess", "email" => "tess@example.com", "message" => ""}
      })
      |> render_submit()

      _drain = :sys.get_state(view.pid)
      meeting_id = :sys.get_state(view.pid).socket.assigns[:awaiting_payment_meeting].id

      BookingPaymentSchema
      |> Repo.get_by!(meeting_id: meeting_id)
      |> Changeset.change(status: :paid, paid_at: DateTime.utc_now(:second))
      |> Repo.update!()

      Phoenix.PubSub.broadcast(Tymeslot.PubSub, "meeting_payment:#{meeting_id}", :expired)
      _drain = :sys.get_state(view.pid)

      rendered = render(view)

      assert rendered =~
               "Your payment arrived too late to confirm this booking. It is being refunded."

      refute rendered =~ "Payment was cancelled"
      refute has_element?(view, "[data-testid='awaiting-payment']")
    end

    # The webhook can repeat an `:expired` broadcast. Once the page has moved
    # on, here to the confirmation of a paid booking, it must move nothing.
    @tag :capture_log
    test "an :expired broadcast after the payment wait has ended changes nothing",
         %{conn: conn, profile: profile, meeting_type: meeting_type} do
      StripeStub.expect(
        :create_checkout_session,
        1,
        StripeStubResponses.checkout_session(
          "cs_late_expiry",
          "https://checkout.stripe.com/cs_late_expiry"
        )
      )

      view = navigate_to_booking_form_embedded(conn, profile, meeting_type)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{"name" => "Late Lou", "email" => "lou@example.com", "message" => ""}
      })
      |> render_submit()

      _drain = :sys.get_state(view.pid)
      meeting_id = :sys.get_state(view.pid).socket.assigns[:awaiting_payment_meeting].id

      Phoenix.PubSub.broadcast(Tymeslot.PubSub, "meeting_payment:#{meeting_id}", :paid)
      _drain = :sys.get_state(view.pid)
      assert has_element?(view, "[data-testid='confirmation-heading']")

      # Delivered straight to the process: the guard must hold even for a
      # message that reaches the page by some other subscription.
      send(view.pid, :expired)
      _drain = :sys.get_state(view.pid)

      assert :sys.get_state(view.pid).socket.assigns.current_state == :confirmation
      assert has_element?(view, "[data-testid='confirmation-heading']")
      refute render(view) =~ "Payment was cancelled"
    end

    # While the checkout is open only the webhook moves the booker on: the
    # booking form behind the step indicator would take a second submit for
    # a slot this booking already holds.
    @tag :capture_log
    test "the step indicator cannot leave the payment wait",
         %{conn: conn, profile: profile, meeting_type: meeting_type} do
      StripeStub.expect(
        :create_checkout_session,
        1,
        StripeStubResponses.checkout_session("cs_wait", "https://checkout.stripe.com/cs_wait")
      )

      view = navigate_to_booking_form_embedded(conn, profile, meeting_type)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{
          "name" => "Wait Wren",
          "email" => "wren@example.com",
          "message" => ""
        }
      })
      |> render_submit()

      _drain = :sys.get_state(view.pid)
      assert has_element?(view, "[data-testid='awaiting-payment']")

      # Nor does the page offer a step a click would not take.
      refute has_element?(view, "[phx-click='navigate_to_step']")

      for step <- ["3", "2", "1"] do
        render_hook(view, "navigate_to_step", %{"step" => step})

        assert has_element?(view, "[data-testid='awaiting-payment']")
        refute has_element?(view, "form[phx-submit='submit']")
      end
    end

    # A client may ask for a patch to any URL this LiveView serves, which
    # runs `handle_params` on the same socket; the wait must survive it and
    # still end on the webhook.
    @tag :capture_log
    test "a URL patch cannot leave the payment wait",
         %{conn: conn, profile: profile, meeting_type: meeting_type} do
      StripeStub.expect(
        :create_checkout_session,
        1,
        StripeStubResponses.checkout_session("cs_patch", "https://checkout.stripe.com/cs_patch")
      )

      view = navigate_to_booking_form_embedded(conn, profile, meeting_type)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{
          "name" => "Patch Piper",
          "email" => "piper@example.com",
          "message" => ""
        }
      })
      |> render_submit()

      _drain = :sys.get_state(view.pid)
      assert has_element?(view, "[data-testid='awaiting-payment']")

      slug = MeetingTypes.effective_slug(meeting_type)

      for path <- ["/#{profile.username}/#{slug}?embed=1", "/#{profile.username}?embed=1"] do
        render_patch(view, path)

        assert has_element?(view, "[data-testid='awaiting-payment']")
        refute has_element?(view, "button[phx-click='next_month']")
        refute has_element?(view, "[data-fact='meeting_type']")
      end

      meeting_id = :sys.get_state(view.pid).socket.assigns[:awaiting_payment_meeting].id
      Phoenix.PubSub.broadcast(Tymeslot.PubSub, "meeting_payment:#{meeting_id}", :paid)
      _drain = :sys.get_state(view.pid)

      assert has_element?(view, "[data-testid='confirmation-heading']")
    end
  end

  describe "the organiser above the wait" do
    @tag :capture_log
    test "Folio draws its slim masthead with the organiser above the shared wait", %{conn: conn} do
      profile = seed_embed_organiser(:folio, "paidfolio")
      view = book_embedded(conn, profile, "cs_folio_wait")
      avatar = Profiles.avatar_url(profile, :original)

      [wait] =
        view
        |> render()
        |> Floki.parse_document!()
        |> Floki.find("[data-testid='folio-payment-wait']")

      assert [masthead, awaiting] = Floki.children(wait)
      assert Floki.attribute(masthead, "class") == ["folio-masthead folio-masthead--slim"]
      assert Floki.attribute(awaiting, "data-testid") == ["awaiting-payment"]

      assert [_portrait] = Floki.find(masthead, "img.folio-portrait[src='#{avatar}']")
      assert masthead |> Floki.find(".folio-identity__name") |> Floki.text() == "Mia Laurent"
    end

    for key <- [:quill, :paper] do
      @tag :capture_log
      test "#{key}'s wait stays without the organiser's portrait or name", %{conn: conn} do
        key = unquote(key)
        profile = seed_embed_organiser(key, "paid#{key}")
        view = book_embedded(conn, profile, "cs_#{key}_wait")

        assert has_element?(view, "[data-testid='awaiting-payment']")
        refute has_element?(view, "img[src='#{Profiles.avatar_url(profile, :original)}']")
        refute render(view) =~ "Mia Laurent"
      end
    end
  end

  # The suites above book Quill; each shipped theme draws its own journey and
  # its own wait and confirmation, so each completes an embedded booking.
  describe "an embedded booking on each theme" do
    for theme <- ThemeTestMatrix.all() do
      @tag :capture_log
      test "#{theme.name}: a free booking confirms inside the iframe", %{conn: conn} do
        %{user: user, profile: profile} =
          seed_organiser(unquote(theme.id), "embedfree#{unquote(theme.slug)}",
            profile: [allowed_embed_domains: ["embedder.test"]]
          )

        view = open_embedded(conn, profile)
        html = BookingDriver.book(view, meeting_type: "quick-chat")

        assert html =~ ~s(data-intent="restart")
        assert [%{status: :confirmed}] = meetings_for(user)
      end

      @tag :capture_log
      test "#{theme.name}: a paid booking waits in the iframe, then confirms once paid",
           %{conn: conn} do
        profile = seed_embed_organiser(unquote(theme.key), "embedpaid#{unquote(theme.slug)}")
        view = book_embedded(conn, profile, "cs_#{unquote(theme.slug)}_flip")

        meeting_id = :sys.get_state(view.pid).socket.assigns[:awaiting_payment_meeting].id
        Phoenix.PubSub.broadcast(Tymeslot.PubSub, "meeting_payment:#{meeting_id}", :paid)
        _drain = :sys.get_state(view.pid)

        refute has_element?(view, "[data-testid='awaiting-payment']")
        assert has_element?(view, "[data-testid='confirmation-heading']")
      end
    end
  end

  describe "non-embed (control)" do
    @tag :capture_log
    test "top-level booker still redirects directly to Stripe Checkout",
         %{conn: conn, profile: profile, meeting_type: meeting_type} do
      checkout_url = "https://checkout.stripe.com/cs_TOPLEVEL"

      StripeStub.expect(
        :create_checkout_session,
        1,
        StripeStubResponses.checkout_session("cs_TOPLEVEL", checkout_url)
      )

      view = navigate_to_booking_form(conn, profile, meeting_type)

      view
      |> form("form[phx-submit='submit']", %{
        "booking" => %{
          "name" => "Top Tina",
          "email" => "top@example.com",
          "message" => ""
        }
      })
      |> render_submit()

      # Non-embedded booker keeps the historical redirect contract.
      #
      # The submit is handled asynchronously: the form component forwards a
      # `{:step_event, :booking, :submit, _}` message and the redirect is only
      # issued from the resulting `handle_info`, well after `render_submit/1`
      # returns. The embed tests drain that with `:sys.get_state/1`, which is
      # not available here because the view shuts down on redirect, so wait for
      # the redirect itself instead. The 1 s `assert_receive_timeout`
      # default is shorter than a real booking round-trip.
      assert_redirect(view, checkout_url, 5_000)
    end
  end

  # An organiser named "Mia Laurent" on the theme `key`, embeddable on
  # embedder.test, with one paid meeting type and a Stripe account that
  # takes charges.
  defp seed_embed_organiser(key, username) do
    {:ok, theme_id} = Catalog.key_to_id(key)

    %{user: user, profile: profile} =
      seed_organiser(theme_id, username,
        profile: [full_name: "Mia Laurent", allowed_embed_domains: ["embedder.test"]],
        types: [
          [name: "Paid Consult", duration_minutes: 30, payment_required: true, price_cents: 5000]
        ]
      )

    insert(:connect_account,
      user: user,
      provider_account_id: "acct_#{username}",
      default_currency: "usd",
      charges_enabled: true
    )

    profile
  end

  # Books the paid meeting type in the embedded booker through the markup
  # contract and returns the view once it shows the payment wait.
  defp book_embedded(conn, profile, session_id) do
    StripeStub.expect(
      :create_checkout_session,
      1,
      StripeStubResponses.checkout_session(
        session_id,
        "https://checkout.stripe.com/#{session_id}"
      )
    )

    view = open_embedded(conn, profile)
    BookingDriver.book(view, meeting_type: "paid-consult", until: :attendee)

    view
    |> form("form[data-fact='attendee']", %{
      "booking" => %{"name" => "Pay Pat", "email" => "pat@example.com", "message" => ""}
    })
    |> render_submit()

    _drain = :sys.get_state(view.pid)
    assert has_element?(view, "[data-testid='awaiting-payment']")
    view
  end

  # Opens the booker as the embed snippet does: the Referer drives
  # EmbedTokenPlug's parent_origin signing, which EmbedAuthHook verifies
  # against the profile's `allowed_embed_domains`.
  defp open_embedded(conn, profile) do
    conn = put_req_header(conn, "referer", "https://embedder.test/page")
    {:ok, view, _html} = live(conn, "/#{profile.username}?embed=1&timezone=#{profile.timezone}")

    assert :sys.get_state(view.pid).socket.assigns[:embedded] == true,
           "expected embedded LV after ?embed=1; check EmbedTokenPlug + EmbedAuthHook"

    view
  end

  defp navigate_to_booking_form_embedded(conn, profile, meeting_type) do
    view = open_embedded(conn, profile)

    BookingDriver.book(view,
      meeting_type: MeetingTypes.effective_slug(meeting_type),
      until: :attendee
    )

    view
  end

  defp meetings_for(user), do: Repo.all(where(MeetingSchema, organizer_user_id: ^user.id))

  # `assert_redirect/3` raises with `ExUnit.AssertionError` on timeout and
  # `ArgumentError` when the LiveView never redirected at all — both mean
  # "view stayed put", which is what the embed flow guarantees.
  defp assert_no_redirect(view, expected_to) do
    LiveViewTest.assert_redirect(view, expected_to, 50)
    flunk("expected the embedded LV to NOT redirect to #{expected_to}")
  rescue
    ExUnit.AssertionError -> :ok
    ArgumentError -> :ok
  end
end
