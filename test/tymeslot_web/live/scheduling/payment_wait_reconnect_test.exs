defmodule TymeslotWeb.Live.Scheduling.PaymentWaitReconnectTest do
  @moduledoc """
  An embedded page waiting for its Stripe Checkout whose socket reconnects:
  the LiveView is mounted again from the URL in the iframe's address bar,
  while the payment lands, or lapses, in the meantime or afterwards
  (`TymeslotWeb.Themes.Shared.PaymentWait`).

  Walked for a meeting, a group seat and a series, whose payments are three
  different records with three different ways to end. Each reaches the
  confirmation and tells the embedding page once (`booking_success`, which
  runs its `onSuccess` and its redirect), or returns to the choices the
  booking was made from. The rest covers who may come back to a wait: only an
  embedded page of the same host, mounting with a reference that is signed
  and recent.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :payments
  @moduletag :scheduling
  @moduletag :integration

  import Ecto.Query, only: [order_by: 2, where: 2]
  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.JourneyFixtureHelpers, only: [live_assigns: 1, seed_organiser: 3]

  alias Ecto.Changeset
  alias Phoenix.Token
  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.CalendarMock
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionExpired
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.StripeWebhookFixtures
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.Endpoint
  alias TymeslotWeb.ThemeTestMatrix

  @waiting "[data-testid='awaiting-payment']"
  @confirmed "[data-testid='confirmation-heading']"
  @form "form[data-fact='attendee']:not([data-alternate])"

  @paid [
    duration_minutes: 30,
    payment_required: true,
    price_cents: 5000,
    redirect_url: "https://example.com/thanks",
    redirect_pass_details: true
  ]

  @types %{
    meeting: [name: "Paid Consult"],
    seat: [name: "Paid Class", max_participants: 5],
    series: [
      name: "Paid Course",
      series_mode: :recurring,
      series_frequency: :weekly,
      series_interval: 1,
      series_min_occurrences: 4,
      series_max_occurrences: 4
    ]
  }

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)

    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true,
      payment_application_fee_bp: 50
    )

    TestMocks.setup_all_mocks()

    CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _user_id -> {:error, :no_integration} end)

    # The completion webhook looks up the charge; these payments have none.
    StripeStub.stub(
      :retrieve_payment_intent,
      StripeFixtures.object("payment_intent_with_latest_charge", %{"latest_charge" => nil})
    )

    :ok
  end

  for kind <- [:meeting, :seat, :series] do
    describe "a paid #{kind}" do
      @describetag :capture_log

      setup %{conn: conn} do
        await_payment(conn, unquote(kind), "1", "wait-#{unquote(kind)}")
      end

      test "paid after the reconnect, confirms and tells the embedding page once",
           %{view: view, host: host} do
        view = reconnect(view)
        assert has_element?(view, @waiting)
        refute_push_event(view, "booking_success", _payload, 50)

        pay(host)

        assert_confirmed_once(view, host)
      end

      test "paid before the reconnect, confirms and tells the embedding page once",
           %{view: view, host: host} do
        url = BookingTestHelpers.last_patched_url(view)
        pay(host)

        view = mount_embedded(url)

        assert_confirmed_once(view, host)
      end

      test "lapsed after the reconnect, returns to the choices made",
           %{view: view, host: host} do
        chosen = chosen(view)
        view = reconnect(view)
        assert has_element?(view, @waiting)

        lapse(host)

        assert_returned(view, chosen)
      end

      test "lapsed before the reconnect, returns to the choices made",
           %{view: view, host: host} do
        chosen = chosen(view)
        url = BookingTestHelpers.last_patched_url(view)
        lapse(host)

        view = mount_embedded(url)

        assert_returned(view, chosen)
      end

      test "paid too late before the reconnect, says it is being refunded",
           %{view: view, host: host} do
        chosen = chosen(view)
        url = BookingTestHelpers.last_patched_url(view)
        start_booked_meetings(host)
        pay(host)

        view = mount_embedded(url)

        assert_returned(view, chosen, "Your payment arrived too late to confirm this booking.")
      end
    end
  end

  # Each theme draws its own journey, and a declared one keeps its choices
  # in its path as well.
  describe "on each theme" do
    for theme <- ThemeTestMatrix.all() do
      @tag :capture_log
      test "#{theme.name}: the wait, then the confirmation, survive a reconnect", %{conn: conn} do
        %{view: view, host: host} =
          await_payment(conn, :meeting, unquote(theme.id), "wait-#{unquote(theme.slug)}")

        chosen = chosen(view)
        view = reconnect(view)
        assert has_element?(view, @waiting)
        assert chosen(view) == chosen

        pay(host)

        assert_confirmed_once(view, host)
      end

      @tag :capture_log
      test "#{theme.name}: a payment lapsed meanwhile returns to the choices", %{conn: conn} do
        %{view: view, host: host} =
          await_payment(conn, :meeting, unquote(theme.id), "lapse-#{unquote(theme.slug)}")

        chosen = chosen(view)
        url = BookingTestHelpers.last_patched_url(view)
        lapse(host)

        assert_returned(mount_embedded(url), chosen)
      end
    end
  end

  describe "what a resumed booking says" do
    @describetag :capture_log

    # Nothing of the booking is left in the socket, so every detail comes from
    # the stored booking: the campaign tag too, dropped from the URL here.
    test "comes from the stored booking, whatever the URL says", %{conn: conn} do
      %{view: view, host: host} =
        await_payment(conn, :meeting, "1", "wait-stored", %{"utm_source" => "newsletter"})

      url =
        view
        |> BookingTestHelpers.last_patched_url()
        |> change_query(&(&1 |> Map.delete("utm_source") |> Map.put("time", "3:00 AM")))

      meeting = Repo.get_by!(MeetingSchema, organizer_user_id: host.user.id)
      pay(host)
      view = mount_embedded(url)

      assert_push_event(view, "booking_success", %{redirect_url: redirect_url, data: data}, 5_000)
      assert data.utmSource == "newsletter"
      assert data.inviteeEmail == "pat@example.com"
      assert data.inviteeFullName == "Pay Pat"
      assert data.inviteeUuid == meeting.calendar_uid
      assert String.starts_with?(redirect_url, "https://example.com/thanks?")
      refute redirect_url =~ meeting.uid

      refute live_assigns(view).selected_time == "3:00 AM"
    end

    test "a second reconnect finds the same wait", %{conn: conn} do
      %{view: view, host: host} = await_payment(conn, :meeting, "1", "wait-twice")
      url = BookingTestHelpers.last_patched_url(view)
      first = mount_embedded(url)

      # The page's own patches keep the reference and the choices.
      send(first.pid, :refresh_availability)
      _drain = render(first)
      assert live_assigns(first).page_query_params == query(url)

      second = mount_embedded(url)
      assert has_element?(second, @waiting)

      pay(host)

      assert_confirmed_once(second, host)
    end
  end

  describe "the wait" do
    @describetag :capture_log

    setup %{conn: conn}, do: await_payment(conn, :meeting, "1", "wait-guard")

    test "once resumed, cannot be left by a URL patch", %{view: view, host: host} do
      view = reconnect(view)

      for path <- [
            "/#{host.profile.username}?embed=1",
            "/#{host.profile.username}/paid-consult?embed=1&payment_token=forged"
          ] do
        render_patch(view, path)
        assert has_element?(view, @waiting)
      end

      pay(host)
      assert_push_event(view, "booking_success", _payload, 5_000)
      assert has_element?(view, @confirmed)
    end

    test "cannot be entered by a URL patch", %{view: view, host: host} do
      token = payment_token(view)
      pay(host)
      other = mount_embedded("/#{host.profile.username}?embed=1&timezone=UTC")

      render_patch(other, "/#{host.profile.username}?embed=1&payment_token=#{token}")

      assert_no_booking_shown(other)
      BookingDriver.choose_meeting_type(other, "paid-consult")
      refute query(BookingTestHelpers.last_patched_url(other))["payment_token"]
    end

    test "is forgotten by the URL once another booking is started", %{view: view, host: host} do
      view = reconnect(view)
      pay(host)
      assert has_element?(view, @confirmed)

      BookingDriver.restart(view)

      refute query(BookingTestHelpers.last_patched_url(view))["payment_token"]
      assert live_assigns(view).payment_token == nil
    end
  end

  # Every one of these has been paid, so a reference wrongly taken would show
  # the booker's confirmation.
  describe "a reference that is refused" do
    @describetag :capture_log

    setup %{conn: conn} do
      %{view: view, host: host} = await_payment(conn, :meeting, "1", "wait-refused")
      url = BookingTestHelpers.last_patched_url(view)
      pay(host)
      %{url: url, host: host}
    end

    test "a tampered one", %{url: url} do
      # Its payload is another booking's, under the first one's signature.
      [header, _payload, signature] =
        url |> query() |> Map.fetch!("payment_token") |> String.split(".")

      [_header, payload, _signature] =
        "forged" |> then(&Token.sign(Endpoint, "salt", &1)) |> String.split(".")

      forged = Enum.join([header, payload, signature], ".")

      assert_no_booking_shown(mount_embedded(with_token(url, forged)))
    end

    test "one signed for something else", %{url: url, host: host} do
      token = Token.sign(Endpoint, "booking owner preview", reference(host))
      assert_no_booking_shown(mount_embedded(with_token(url, token)))
    end

    test "an expired one", %{url: url, host: host} do
      # The same reference signed just now is taken, so its age is what is refused.
      sign = &Token.sign(Endpoint, "embedded payment wait", reference(host), signed_at: &1)
      now = System.system_time(:second)

      assert_no_booking_shown(mount_embedded(with_token(url, sign.(now - 3601))))
      assert url |> with_token(sign.(now)) |> mount_embedded() |> has_element?(@confirmed)
    end

    test "one from another host's page", %{url: url} do
      other = seed(:meeting, "1", "wait-other-host")
      token = query(url)["payment_token"]

      view =
        mount_embedded(
          "/#{other.profile.username}?embed=1&timezone=UTC&payment_token=#{URI.encode_www_form(token)}"
        )

      assert live_assigns(view).organizer_user_id == other.user.id
      assert_no_booking_shown(view)
    end

    # Signed for this page's host, but naming a booking made with another.
    test "one naming another host's booking", %{url: url, host: host} do
      other = seed(:meeting, "1", "wait-other-booking")
      {_host_id, booking} = reference(host)
      token = Token.sign(Endpoint, "embedded payment wait", {other.user.id, booking})

      view =
        url
        |> with_token(token)
        |> String.replace(host.profile.username, other.profile.username)
        |> mount_embedded()

      assert live_assigns(view).organizer_user_id == other.user.id
      assert_no_booking_shown(view)
    end

    test "one on a page that is not embedded", %{url: url} do
      {:ok, view, _html} = live(build_conn(), change_query(url, &Map.delete(&1, "embed")))
      refute live_assigns(view)[:embedded]
      assert_no_booking_shown(view)
    end
  end

  defp seed(kind, theme_id, username) do
    host =
      seed_organiser(theme_id, username,
        profile: [allowed_embed_domains: ["embedder.test"]],
        types: [Keyword.merge(@paid, Map.fetch!(@types, kind))]
      )

    insert(:connect_account,
      user: host.user,
      provider_account_id: account(host),
      default_currency: "eur",
      charges_enabled: true
    )

    host
  end

  defp account(host), do: "acct_#{host.profile.username}"

  # Books the host's paid type in an embed, up to the payment wait.
  defp await_payment(conn, kind, theme_id, username, params \\ %{}) do
    host = seed(kind, theme_id, username)
    session_id = "cs_" <> username

    StripeStub.expect(
      :create_checkout_session,
      1,
      StripeStubResponses.checkout_session(
        session_id,
        "https://checkout.stripe.com/#{session_id}"
      )
    )

    query = params |> Map.merge(%{"embed" => "1", "timezone" => "UTC"}) |> URI.encode_query()
    view = mount_embedded(conn, "/#{username}?#{query}")
    BookingDriver.book(view, until: :attendee)

    view
    |> form(@form, %{
      "booking" => %{"name" => "Pay Pat", "email" => "pat@example.com", "message" => ""}
    })
    |> render_submit()

    _drain = render(view)
    assert has_element?(view, @waiting)
    %{view: view, host: host}
  end

  # The Referer is what an embed's page is signed with, as the browser sends
  # it for the iframe.
  defp mount_embedded(conn \\ build_conn(), url) do
    conn = put_req_header(conn, "referer", "https://embedder.test/page")
    {:ok, view, _html} = live(conn, url)
    assert live_assigns(view).embedded
    view
  end

  # A declared journey's confirmation has an address of its own, which names no
  # booking and sends whoever arrives there to the start.
  defp entry_url(url) do
    if String.ends_with?(URI.parse(url).path, "/thank-you") do
      conn = put_req_header(build_conn(), "referer", "https://embedder.test/page")
      assert {:error, {_redirect, %{to: start}}} = live(conn, url)
      start
    else
      url
    end
  end

  # A dropped socket: the page mounted again from the address bar.
  defp reconnect(view), do: view |> BookingTestHelpers.last_patched_url() |> mount_embedded()

  # What the visitor chose for the booking, and whether they may still go back
  # to the host's other meeting types.
  defp chosen(view) do
    Map.take(live_assigns(view), [
      :selected_date,
      :selected_time,
      :series_choice,
      :entered_via_overview
    ])
  end

  defp payment_token(view),
    do: view |> BookingTestHelpers.last_patched_url() |> query() |> Map.fetch!("payment_token")

  defp query(url), do: URI.decode_query(URI.parse(url).query || "")

  defp change_query(url, change) do
    URI.to_string(%{URI.parse(url) | query: url |> query() |> change.() |> URI.encode_query()})
  end

  defp with_token(url, token), do: change_query(url, &Map.put(&1, "payment_token", token))

  defp reference(host) do
    meeting = Repo.get_by!(MeetingSchema, organizer_user_id: host.user.id)
    {host.user.id, {:meeting, meeting.id}}
  end

  defp assert_confirmed_once(view, host) do
    assert_push_event(view, "booking_success", %{redirect_url: redirect_url, data: data}, 5_000)
    assert String.starts_with?(redirect_url, "https://example.com/thanks?")
    assert data.inviteeEmail == "pat@example.com"
    assert has_element?(view, @confirmed)
    refute has_element?(view, @waiting)
    assert live_assigns(view).name == "Pay Pat"
    assert live_assigns(view).paid_payment.amount_cents == payment(host).amount_cents
    refute_push_event(view, "booking_success", _again, 50)

    # The address bar has let go of the booking, so the next reconnect finds
    # nothing to confirm.
    url = BookingTestHelpers.last_patched_url(view)
    refute Map.has_key?(query(url), "payment_token")

    url |> entry_url() |> mount_embedded() |> assert_no_booking_shown()
  end

  defp assert_returned(view, chosen, notice \\ "Payment was cancelled") do
    _settled = render_async(view, 5_000)
    assert render(view) =~ notice
    refute has_element?(view, @waiting)
    refute has_element?(view, @confirmed)
    assert chosen(view) == chosen

    # A series is checked again on arrival, so its sessions come first, still
    # the ones chosen.
    if chosen.series_choice do
      assert has_element?(view, "[data-testid='series-occurrence'][data-status='available']")
      BookingDriver.continue(view)
    end

    assert has_element?(view, @form)
    refute_push_event(view, "booking_success", _payload, 50)

    refute Map.has_key?(query(BookingTestHelpers.last_patched_url(view)), "payment_token")
  end

  defp assert_no_booking_shown(view) do
    html = render(view)
    refute has_element?(view, @waiting)
    refute has_element?(view, @confirmed)
    refute html =~ "Pay Pat"
    refute html =~ "pat@example.com"
    refute html =~ "Payment was cancelled"
    refute_push_event(view, "booking_success", _payload, 50)
  end

  defp payment(host), do: Repo.get_by!(BookingPaymentSchema, host_user_id: host.user.id)

  defp pay(host) do
    payment = payment(host)

    event =
      event(host, payment, "checkout.session.completed", %{
        "payment_intent" => "pi_#{payment.id}",
        "payment_status" => "paid",
        "amount_total" => payment.amount_cents,
        "currency" => payment.currency
      })

    assert :ok = CheckoutSessionCompleted.handle(event)
  end

  # The booked time comes round before the payment does, which refuses it.
  defp start_booked_meetings(host) do
    now = DateTime.utc_now(:second)

    MeetingSchema
    |> where(organizer_user_id: ^host.user.id)
    |> order_by(:start_time)
    |> Repo.all()
    |> Enum.with_index(fn meeting, index ->
      start = DateTime.add(now, index * 7 * 24 * 60 - 10, :minute)

      meeting
      |> Changeset.change(start_time: start, end_time: DateTime.add(start, 30, :minute))
      |> Repo.update!()
    end)
  end

  defp lapse(host) do
    event =
      event(host, payment(host), "checkout.session.expired", %{
        "payment_status" => "unpaid",
        "status" => "expired"
      })

    assert :ok = CheckoutSessionExpired.handle(event)
  end

  defp event(host, payment, type, object) do
    {reference, metadata} = checkout_reference(payment)

    "checkout.session.completed"
    |> StripeWebhookFixtures.event()
    |> Map.merge(%{
      "id" => "evt_#{payment.id}_#{type}",
      "type" => type,
      "account" => account(host)
    })
    |> update_in(["data", "object"], fn session ->
      session
      |> Map.merge(%{
        "id" => payment.provider_checkout_id,
        "client_reference_id" => reference,
        "metadata" => metadata
      })
      |> Map.merge(object)
    end)
  end

  # How each checkout names what it pays for.
  defp checkout_reference(%{seat_hold_id: id}) when is_binary(id),
    do: {"seat_hold:" <> id, %{"seat_hold_id" => id}}

  defp checkout_reference(%{series_id: id}) when is_binary(id),
    do: {"series:" <> id, %{"series_id" => id}}

  defp checkout_reference(%{meeting_id: id}), do: {id, %{"meeting_id" => id}}
end
