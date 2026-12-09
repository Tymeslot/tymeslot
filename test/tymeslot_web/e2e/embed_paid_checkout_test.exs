defmodule TymeslotWeb.E2E.EmbedPaidCheckoutTest do
  @moduledoc """
  A paid booking made inside an embed leaves the frame for checkout.

  Stripe Checkout refuses to be framed, so a framed booker never navigates
  to it: the LiveView pushes `payment_redirect_open_tab` and the
  `PaymentRedirectOpenTab` hook opens the checkout in a new tab with
  `window.open`, while the frame waits on the "complete your payment" view. The LiveView half is
  covered by `EmbedPaidBookingTest`; this drives the hook in a browser, on a
  host page of another origin that frames the booking page through
  `embed.js`.

  Stripe is stubbed at HTTP level, and the checkout address the stub hands
  back is a page on the host's server, so the new tab has somewhere to land
  without the network.
  """
  use TymeslotWeb.BrowserCase, async: false

  import Ecto.Query, only: [where: 2]
  import TymeslotWeb.E2E.BookerSteps

  alias Ecto.Changeset
  alias PlaywrightEx.Connection
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias TymeslotWeb.E2E.HostSite
  alias TymeslotWeb.Endpoint

  @moduletag :e2e
  @moduletag :payments
  @moduletag :themes
  @moduletag sync: :browser

  # The booking page's LiveView is not one of the test's `$callers`.
  setup {StripeStub, :shared!}

  # Core ships with meeting payments off; without these the paid branch
  # stops at `:payments_unavailable` before reaching Stripe.
  @moduletag app_config: [
               tymeslot: [
                 feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
                 meeting_payments_enabled: true,
                 payment_application_fee_bp: 50
               ]
             ]

  test "a paid booking in an embed opens checkout in a new tab and the frame waits",
       %{conn: conn} do
    {user, profile} = create_paid_profile()
    session_id = "cs_E2E_embed"

    site =
      HostSite.start!(%{
        "/" => HostSite.page(~s(<div id="tymeslot-booking" data-username="#{profile.username}"
                            data-theme="1" data-layout="column"></div>)),
        "/checkout/#{session_id}" =>
          "<!doctype html><title>Checkout</title><h1 id=\"checkout\">Pay here</h1>"
      })

    checkout_url = site <> "/checkout/#{session_id}"

    StripeStub.expect(
      :create_checkout_session,
      StripeStubResponses.checkout_session(session_id, checkout_url)
    )

    # Every page the browser context opens from here on is announced to the
    # test process.
    :ok = PlaywrightEx.subscribe(conn.context_id)

    conn
    |> resize_window(1280, 900)
    |> visit(site <> "/")
    |> within_frame("#tymeslot-booking iframe[title='Booking Widget']", fn frame ->
      frame
      |> assert_attached("html[data-embedded]")
      |> wait_for_live()
      |> click("[data-testid='duration-option']", "Paid Embed Consult")
      |> pick_first_slot()
      |> assert_has("[data-testid='booking-form']")
      |> fill_field("input[name='booking[name]']", "Embed Payer")
      |> fill_field("input[name='booking[email]']", "payer@example.com")
      |> click("[data-testid='submit-booking']")
      # The frame stays on the booking page and says where the checkout went.
      |> assert_has("[data-testid='awaiting-payment']")
      |> assert_has("[data-testid='awaiting-payment-fallback-link'][href='#{checkout_url}']")
      |> tap(&assert(evaluate_script(&1, "return window.location.origin;") == Endpoint.url()))
    end)

    # The checkout opened in a tab of its own, the only one; the host page
    # did not move.
    checkout = await_new_page(conn)

    checkout
    |> assert_has("#checkout", text: "Pay here")
    |> tap(&assert(location(&1) == checkout_url))

    refute_received {:playwright_msg, %{guid: _, method: :page}}
    assert location(conn) == site <> "/"

    assert [%MeetingSchema{status: :awaiting_payment}] =
             Repo.all(where(MeetingSchema, organizer_user_id: ^user.id))
  end

  # The session pointed at the next page the browser context opens, a popup
  # or a new tab, announced to the test process by the context's `page`
  # event (`PlaywrightEx.subscribe/2` above).
  defp await_new_page(conn) do
    assert_receive {:playwright_msg,
                    %{guid: guid, method: :page, params: %{page: %{guid: page_id}}}}
                   when guid == conn.context_id,
                   5_000

    %{main_frame: %{guid: frame_id}} =
      Connection.initializer!(PlaywrightEx.Supervisor.Connection, page_id)

    %{conn | page_id: page_id, frame_id: frame_id}
  end

  defp location(conn), do: evaluate_script(conn, "return window.location.href;")

  defp create_paid_profile do
    user = create_onboarded_user()
    insert(:calendar_integration, user_id: user.id, user: user)

    insert(:connect_account,
      user: user,
      default_currency: "usd",
      charges_enabled: true
    )

    insert(:meeting_type,
      user: user,
      name: "Paid Embed Consult",
      duration_minutes: 30,
      is_active: true,
      payment_required: true,
      price_cents: 5000
    )

    profile =
      user.id
      |> Profiles.get_profile()
      |> Changeset.change(allowed_embed_domains: ["127.0.0.1"])
      |> Repo.update!()

    {user, profile}
  end
end
