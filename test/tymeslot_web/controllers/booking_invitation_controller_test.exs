defmodule TymeslotWeb.BookingInvitationControllerTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :controllers
  @moduletag :bookings

  import Tymeslot.AddressFormTestHelpers
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 2]
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Phoenix.Flash
  alias Tymeslot.Invitations
  alias Tymeslot.Repo
  alias TymeslotWeb.Live.Scheduling.InvitationMessages

  setup do
    user = insert(:user)
    profile = insert(:profile, user: user, username: "invitehost")

    type =
      insert(:meeting_type, user: user, name: "Coaching", slug: "coaching", invitation_only: true)

    {:ok, invitation} = Invitations.create(user.id, type, %{})
    %{user: user, profile: profile, type: type, invitation: invitation}
  end

  test "a valid invitation redirects to the meeting type with the token", %{
    conn: conn,
    invitation: invitation
  } do
    conn = get(conn, "/invite/#{invitation.token}")

    assert redirected_to(conn, 302) ==
             "/invitehost/coaching?invite=" <> URI.encode_www_form(invitation.token)

    assert Enum.join(get_resp_header(conn, "cache-control")) =~ "no-store"
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
  end

  describe "a link that can no longer book redirects to the profile with a message" do
    test "used", %{conn: conn, user: user, invitation: invitation} do
      insert(:meeting, organizer_user: user, status: :confirmed, invitation_id: invitation.id)

      assert_refused(conn, invitation, :used)
    end

    test "expired", %{conn: conn, invitation: invitation} do
      invitation
      |> Changeset.change(
        expires_at: DateTime.utc_now() |> DateTime.add(-60) |> DateTime.truncate(:second)
      )
      |> Repo.update!()

      assert_refused(conn, invitation, :expired)
    end

    test "revoked", %{conn: conn, user: user, invitation: invitation} do
      {:ok, _revoked} = Invitations.revoke(user.id, invitation.id)

      assert_refused(conn, invitation, :revoked)
    end
  end

  test "a paid type whose host can't take payments redirects to the profile with a message, until they can",
       %{conn: conn, user: user, type: type, invitation: invitation} do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    type |> Changeset.change(payment_required: true, price_cents: 5000) |> Repo.update!()

    assert_refused(conn, invitation, :unsellable)

    insert(:connect_account, user: user, default_currency: "eur", charges_enabled: true)
    conn = get(conn, "/invite/#{invitation.token}")
    assert redirected_to(conn, 302) =~ "/invitehost/coaching?invite="
  end

  describe "the refusal is in the language the host's page is shown in" do
    setup %{user: user, invitation: invitation} do
      {:ok, _revoked} = Invitations.revoke(user.id, invitation.id)
      :ok
    end

    test "a browser language the host offers", %{conn: conn, invitation: invitation} do
      assert flash_for(conn, invitation, "de") == message_in("de", :revoked)
    end

    test "a booking-only language, while the host offers every language", %{
      conn: conn,
      invitation: invitation
    } do
      dutch = message_in("nl", :revoked)
      assert dutch != message_in("en", :revoked)
      assert flash_for(conn, invitation, "nl") == dutch
    end

    test "not a language the host does not offer", %{
      conn: conn,
      profile: profile,
      invitation: invitation
    } do
      profile
      |> Changeset.change(
        content_locale: "en",
        translation_locales: ["de"],
        offer_all_locales: false
      )
      |> Repo.update!()

      assert flash_for(conn, invitation, "nl") == message_in("en", :revoked)
      assert flash_for(conn, invitation, "nl, de;q=0.8") == message_in("de", :revoked)
    end

    test "in the form the host addresses guests in", %{
      conn: conn,
      profile: profile,
      invitation: invitation
    } do
      profile |> Changeset.change(guest_address_form: "informal") |> Repo.update!()

      conn
      |> flash_for(invitation, "de")
      |> assert_addressed("Wende dich bitte an den Gastgeber", "Wenden Sie sich")
    end
  end

  test "an unknown token is a 404", %{conn: conn} do
    assert_error_sent 404, fn -> get(conn, "/invite/not-a-real-token") end
  end

  test "a type no longer invitation-only is a 404", %{
    conn: conn,
    type: type,
    invitation: invitation
  } do
    type |> Changeset.change(invitation_only: false) |> Repo.update!()

    assert_error_sent 404, fn -> get(conn, "/invite/#{invitation.token}") end
  end

  describe "rate limiting" do
    test "too many requests from one address get a 429 before the token is looked at", %{
      conn: conn,
      invitation: invitation
    } do
      # An address of its own, so no other test's requests share the bucket.
      conn = %{conn | remote_ip: {198, 51, 100, rem(System.unique_integer([:positive]), 250) + 1}}

      for _attempt <- 1..30 do
        assert conn
               |> recycle_with_ip()
               |> get("/invite/#{invitation.token}")
               |> redirected_to(302)
      end

      refused = conn |> recycle_with_ip() |> get("/invite/#{invitation.token}")

      assert text_response(refused, 429) == "Too Many Requests"
      refute response(refused, 429) =~ invitation.token
      assert get_resp_header(refused, "location") == []
      assert Enum.join(get_resp_header(refused, "cache-control")) =~ "no-store"

      # The refusal is per address: another client still follows its link.
      other = %{build_conn() | remote_ip: {192, 0, 2, 77}}
      assert other |> get("/invite/#{invitation.token}") |> redirected_to(302)
    end
  end

  defp recycle_with_ip(conn), do: %{recycle(conn) | remote_ip: conn.remote_ip}

  defp flash_for(conn, invitation, accept_language) do
    conn =
      conn
      |> put_req_header("accept-language", accept_language)
      |> get("/invite/#{invitation.token}")

    assert redirected_to(conn, 302) == "/invitehost"
    Flash.get(conn.assigns.flash, :error)
  end

  defp message_in(locale, reason),
    do:
      Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
        InvitationMessages.message(reason)
      end)

  defp assert_refused(conn, invitation, reason) do
    conn = get(conn, "/invite/#{invitation.token}")

    assert redirected_to(conn, 302) == "/invitehost"
    assert Flash.get(conn.assigns.flash, :error) == InvitationMessages.message(reason)
    refute Flash.get(conn.assigns.flash, :error) =~ invitation.token
  end
end
