defmodule TymeslotWeb.Themes.Shared.PaymentReturnLive.AccessTest do
  @moduledoc """
  Covers who may load the payment-processing return page (shared by every
  theme; driven here under the Quill slug).

  Locks in:
    * authorisation: rejecting a session_id that doesn't match the
      stored Checkout Session id, or one naming no session at all
      (cross-meeting probing),
    * authorisation: rejecting a request whose URL slug doesn't match
      the host's configured booking_theme,
    * the default theme's slug serving a host whose stored theme is
      unknown,
    * the dead render leaving the payment unread until the connected
      mount has authorised the visitor.
  """

  use TymeslotWeb.ConnCase, async: true

  @moduletag :payments
  @moduletag :integration

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Themes.Catalog

  setup do
    user = insert(:user)
    {:ok, profile} = Profiles.get_or_create_profile(user.id)
    {:ok, profile} = Profiles.update_booking_theme(profile, "1")

    %{user: user, profile: profile}
  end

  test "rejects mismatched session_id", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      provider_checkout_id: "cs_ACCESS_REAL"
    )

    assert {:error, {:redirect, %{to: "/"}}} =
             live(conn, ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_FAKE")
  end

  test "rejects a visitor naming no session", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :confirmed)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      status: :paid,
      provider_checkout_id: "cs_ACCESS_REAL"
    )

    assert {:error, {:redirect, %{to: "/"}}} =
             live(conn, ~p"/themes/quill/payment-processing/#{meeting.id}")
  end

  # A payment has no session until its checkout has been opened, and nothing a
  # visitor sends, or leaves out, may match that absence.
  test "rejects every visitor to a payment with no session attached", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment, meeting: meeting, host_user_id: user.id, provider_checkout_id: nil)

    path = ~p"/themes/quill/payment-processing/#{meeting.id}"

    for query <- ["", "?session_id=", "?session_id=cs_GUESS"] do
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, path <> query)
    end
  end

  test "rejects mismatched theme slug (host uses Rhythm)", %{conn: conn, user: user} do
    {:ok, profile} = Profiles.get_profile_by_user_id(user.id)
    {:ok, _profile} = Profiles.update_booking_theme(profile, "2")

    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      provider_checkout_id: "cs_ACCESS_RETURN"
    )

    assert {:error, {:redirect, _info}} =
             live(
               conn,
               ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_ACCESS_RETURN"
             )
  end

  # The booking page and the checkout return URL both serve an unknown theme
  # id as the default theme, so the attendee comes back under its slug.
  test "accepts the default theme's slug for a host whose stored theme is unknown", %{
    conn: conn,
    profile: profile,
    user: user
  } do
    profile |> Changeset.change(booking_theme: "42") |> Repo.update!()

    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      provider_checkout_id: "cs_ACCESS_RETURN"
    )

    slug = Atom.to_string(Catalog.default_key())

    {:ok, _view, html} =
      live(
        conn,
        "/themes/#{slug}/payment-processing/#{meeting.id}?session_id=cs_ACCESS_RETURN"
      )

    assert html =~ "Confirming your payment"
  end

  # The dead render reads the meeting and its organiser for the page's
  # language alone (`PaymentReturn.assign_dead_render_language/3`); the
  # payment is the connected mount's, once the visitor is authorised.
  test "dead render does not load the payment", %{conn: conn, user: user} do
    meeting = insert(:meeting, organizer_user_id: user.id, status: :awaiting_payment)

    insert(:booking_payment,
      meeting: meeting,
      host_user_id: user.id,
      provider_checkout_id: "cs_ACCESS_RETURN"
    )

    ref = TelemetryCapture.attach([[:tymeslot, :repo, :query]])

    get(conn, ~p"/themes/quill/payment-processing/#{meeting.id}?session_id=cs_ACCESS_RETURN")

    received_sources = drain_booking_payment_reads(ref, [])

    assert received_sources == [],
           "Data-loading queries fired during dead render: #{inspect(received_sources)}"
  end

  defp drain_booking_payment_reads(ref, acc) do
    receive do
      {[:tymeslot, :repo, :query], ^ref, _measurements, %{source: "booking_payments"}} ->
        drain_booking_payment_reads(ref, ["booking_payments" | acc])

      {[:tymeslot, :repo, :query], ^ref, _measurements, _metadata} ->
        drain_booking_payment_reads(ref, acc)
    after
      0 -> acc
    end
  end
end
