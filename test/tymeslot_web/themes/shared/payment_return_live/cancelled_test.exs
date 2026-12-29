defmodule TymeslotWeb.Themes.Shared.PaymentReturnLive.CancelledTest do
  @moduledoc """
  Covers the payment-cancelled return page (shared by every theme; driven
  here under the Quill slug). Unlike `payment-processing`, this page does
  not require a session_id match — the attendee may arrive here at any
  point in the flow — but it still verifies the host's configured theme
  matches the URL slug.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :payments
  @moduletag :integration

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Tymeslot.AddressFormTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.Invitations
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionExpired
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.SignedToken
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.TelemetryCapture

  setup do
    user = insert(:user)
    {:ok, profile} = Profiles.get_or_create_profile(user.id)
    {:ok, _profile} = Profiles.update_booking_theme(profile, "1")
    %{user: user}
  end

  test "renders the cancellation copy", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    {:ok, _view, html} =
      live(conn, ~p"/themes/quill/payment-cancelled/#{meeting.id}")

    assert html =~ "Payment cancelled"
  end

  test "addresses the guest in the host's form from the first render", %{conn: conn, user: user} do
    user.id
    |> Profiles.get_profile()
    |> Changeset.change(guest_address_form: "informal")
    |> Repo.update!()

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        status: :awaiting_payment,
        attendee_locale: "de"
      )

    path = ~p"/themes/quill/payment-cancelled/#{meeting.id}"

    static = conn |> get(path) |> html_response(200)
    assert_addressed(static, "Bitte aktiviere es, um fortzufahren.", "Bitte aktivieren Sie")
    assert static =~ ~s(<html lang="de")

    {:ok, view, _html} = live(conn, path)
    view |> render() |> assert_addressed("Deine Buchung wurde nicht bestätigt", "Ihre Buchung")
  end

  test "offers a rebook link to the meeting type's booking page", %{conn: conn, user: user} do
    {:ok, profile} = Profiles.get_profile_by_user_id(user.id)
    {:ok, _profile} = Profiles.change_username(profile, "hosttester")

    meeting_type = insert(:meeting_type, user: user, name: "Paid Consultation")

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        meeting_type_id: meeting_type.id,
        status: :awaiting_payment
      )

    {:ok, _view, html} =
      live(conn, ~p"/themes/quill/payment-cancelled/#{meeting.id}")

    assert html =~ ~s(href="/hosttester/paid-consultation")
    assert html =~ "Return to booking"
  end

  test "rebook link uses the custom slug when the meeting type has one set", %{
    conn: conn,
    user: user
  } do
    {:ok, profile} = Profiles.get_profile_by_user_id(user.id)
    {:ok, _profile} = Profiles.change_username(profile, "hosttester")

    # The name-derived slug would be "paid-consultation"; the custom slug
    # overrides it in the rebook path.
    meeting_type =
      insert(:meeting_type, user: user, name: "Paid Consultation", slug: "vip-consult")

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        meeting_type_id: meeting_type.id,
        status: :awaiting_payment
      )

    {:ok, _view, html} =
      live(conn, ~p"/themes/quill/payment-cancelled/#{meeting.id}")

    assert html =~ ~s(href="/hosttester/vip-consult"), "rebook link must use the custom slug"

    refute html =~ ~s(href="/hosttester/paid-consultation"),
           "rebook link must NOT use the stale name-derived slug"

    assert html =~ "Return to booking"
  end

  describe "a booking made through an invitation" do
    setup do
      %{user: user} = BookingTestHelpers.seed_booking_account("1", "invitehost", "Etc/UTC")

      type =
        insert(:meeting_type,
          user: user,
          name: "Coaching",
          slug: "coaching",
          duration_minutes: 30,
          is_active: true,
          invitation_only: true
        )

      {:ok, invitation} = Invitations.create(user.id, type, %{})

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          meeting_type_id: type.id,
          invitation_id: invitation.id,
          status: :awaiting_payment
        )

      insert(:booking_payment,
        meeting: meeting,
        host_user_id: user.id,
        status: :pending,
        provider_account_id: "acct_TEST",
        provider_checkout_id: "cs_CANCELLED_RETURN"
      )

      # Whichever mount finds the checkout still open ends it at Stripe.
      StripeStub.stub(:expire_checkout_session, StripeFixtures.object("checkout_session_expired"))

      %{invitation: invitation, meeting: meeting}
    end

    test "the guest is told the invitation is held, their checkout is ended, then the way back has it",
         %{conn: conn, invitation: invitation, meeting: meeting} do
      test_pid = self()

      # The guest's mount expires their checkout from a task the LiveView
      # starts; the stub follows the task to the test.
      StripeStub.expect(:expire_checkout_session, 1, fn request ->
        assert request.path == "/v1/checkout/sessions/cs_CANCELLED_RETURN/expire"
        send(test_pid, {:expired_session, request.headers["stripe-account"]})
        StripeFixtures.object("checkout_session_expired", %{"id" => "cs_CANCELLED_RETURN"})
      end)

      {:ok, view, html} = live(conn, guest_path(meeting))

      # The booking page would refuse the invitation as used while this
      # meeting holds it, so there is no link to it yet.
      assert html =~ ~s(data-testid="payment-invitation-held")
      refute html =~ "Return to booking"

      # Leaving the checkout ends it at Stripe rather than at its timeout.
      assert_receive {:expired_session, "acct_TEST"}

      # Stripe's `checkout.session.expired` webhook releases the hold.
      expire_checkout(meeting)

      html = render(view)
      refute html =~ ~s(data-testid="payment-invitation-held")

      [href] =
        html
        |> Floki.parse_document!()
        |> Floki.find("a.payment-page-link")
        |> Floki.attribute("href")

      assert %URI{path: "/invitehost/coaching", query: query} = URI.parse(href)
      assert URI.decode_query(query) == %{"invite" => invitation.token}

      # The link opens the type's times: the entry gate lets the guest in.
      {:ok, booking, _html} = live(build_conn(), href <> "&timezone=Etc/UTC")
      assert has_element?(booking, "[data-fact='date']")
    end

    test "offers the guest the way back with the invitation once the hold has ended", %{
      conn: conn,
      invitation: invitation,
      meeting: meeting
    } do
      expire_checkout(meeting)

      {:ok, _view, html} = live(conn, guest_path(meeting))

      assert html =~ "Return to booking"
      token = URI.encode_www_form(invitation.token)
      assert html =~ ~s(href="/invitehost/coaching?invite=#{token}")
    end

    test "the language switch keeps the guest's proof", %{conn: conn, meeting: meeting} do
      {:ok, view, _html} = live(conn, guest_path(meeting))

      render_hook(view, "change_locale", %{"locale" => "de"})
      {path, _flash} = assert_redirect(view)

      query = URI.decode_query(URI.parse(path).query)
      assert query["locale"] == "de"
      assert Checkout.returned_from_checkout?(meeting.id, query["return_token"])
    end

    # Anyone else holding the meeting id (a shared screen, a log line, a
    # forwarded address) must not learn the token.
    for {label, proof} <- [
          {"no proof", :none},
          {"a proof for another meeting", :other_meeting},
          {"a tampered proof", :tampered}
        ] do
      test "with #{label}, the page never shows the token and leaves the checkout alone", %{
        conn: conn,
        invitation: invitation,
        meeting: meeting
      } do
        path =
          ~p"/themes/quill/payment-cancelled/#{meeting.id}" <>
            proof_query(unquote(proof), meeting)

        {:ok, view, html} = live(conn, path)
        refute html =~ invitation.token
        assert html =~ ~s(data-testid="payment-invitation-withheld")
        refute html =~ "Return to booking"

        # Not even once the hold has ended.
        expire_checkout(meeting)
        html = render(view)
        refute html =~ invitation.token
        refute html =~ URI.encode_www_form(invitation.token)
        assert html =~ ~s(data-testid="payment-invitation-withheld")
      end
    end
  end

  defp proof_query(:none, _meeting), do: ""

  defp proof_query(:other_meeting, _meeting),
    do: "?return_token=" <> SignedToken.sign(:checkout_return, UUID.generate())

  defp proof_query(:tampered, meeting),
    do: "?return_token=" <> SignedToken.sign(:checkout_return, meeting.id) <> "x"

  defp guest_path(meeting),
    do:
      ~p"/themes/quill/payment-cancelled/#{meeting.id}?#{%{return_token: SignedToken.sign(:checkout_return, meeting.id)}}"

  # The real webhook path for a checkout that lapsed: expires the meeting and
  # broadcasts `:expired` on its payment topic.
  defp expire_checkout(meeting) do
    assert :ok =
             CheckoutSessionExpired.handle(%{
               "id" => "evt_expired_#{System.unique_integer([:positive])}",
               "account" => "acct_TEST",
               "data" => %{
                 "object" => %{
                   "id" => "cs_CANCELLED_RETURN",
                   "client_reference_id" => meeting.id
                 }
               }
             })
  end

  test "redirects to / when meeting belongs to a different theme", %{conn: conn, user: user} do
    {:ok, profile} = Profiles.get_profile_by_user_id(user.id)
    {:ok, _profile} = Profiles.update_booking_theme(profile, "2")

    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    assert {:error, {:redirect, %{to: "/"}}} =
             live(conn, ~p"/themes/quill/payment-cancelled/#{meeting.id}")
  end

  # The dead render reads the meeting and its organiser for the page's
  # language alone (`PaymentReturn.assign_dead_render_language/3`); the
  # payment is the connected mount's, once the visitor is authorised.
  test "dead render does not load the payment", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    ref = TelemetryCapture.attach([[:tymeslot, :repo, :query]])

    get(conn, ~p"/themes/quill/payment-cancelled/#{meeting.id}")

    refute_received {[:tymeslot, :repo, :query], ^ref, _measurements,
                     %{source: "booking_payments"}},
                    "Data-loading query fired during dead render"
  end
end
