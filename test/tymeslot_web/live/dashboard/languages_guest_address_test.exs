defmodule TymeslotWeb.Dashboard.LanguagesGuestAddressTest do
  @moduledoc """
  The Languages page's card for how guests are addressed: what it shows as
  chosen, what it stores and when, the words it names for the offered
  languages, and the choice reaching the guest's booking page.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :i18n

  import Mox
  import Tymeslot.AddressFormTestHelpers
  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  @card "[data-testid='guest-address']"
  @reset "#guest-address-form-reset"
  @examples "[data-testid='guest-address-examples']"

  setup :verify_on_exit!

  setup %{conn: conn} = tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()
    without_scoped_config(:tymeslot, :booking_address_form)

    %{user: user} =
      account =
      seed_booking_account(
        "1",
        "address-card-#{System.unique_integer([:positive])}",
        "America/New_York"
      )

    user
    |> Changeset.change(onboarding_completed_at: DateTime.utc_now(:second))
    |> Repo.update!()

    Map.put(
      account,
      :conn,
      conn |> init_test_session(%{}) |> fetch_session() |> log_in_user(user)
    )
  end

  defp offer_only(profile, original, translations) do
    profile
    |> Changeset.change(
      content_locale: original,
      translation_locales: translations,
      offer_all_locales: false
    )
    |> Repo.update!()
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/languages")
    view
  end

  defp choose(view, form), do: view |> element("#guest-address-form-#{form}") |> render_click()

  defp chosen?(view, form),
    do: has_element?(view, ~s|#guest-address-form-#{form}[aria-pressed="true"]|)

  defp german_page(profile) do
    {:ok, page, _html} = live(build_conn(), "/#{profile.username}?locale=de")
    render(page)
  end

  test "choosing informal is saved and shown on the booking page", %{conn: conn, profile: profile} do
    profile |> german_page() |> assert_addressed("Wählen Sie eine Option", "Wähle eine Option")

    view = open(conn)
    assert chosen?(view, "usual")
    assert has_element?(view, @examples, "Deutsch: Sie")

    choose(view, "informal")

    assert render(view) =~ "Form of address saved"
    assert chosen?(view, "informal")
    assert has_element?(view, @examples, "Deutsch: du")
    assert Repo.reload!(profile).guest_address_form == "informal"

    profile |> german_page() |> assert_addressed("Wähle eine Option", "Wählen Sie eine Option")
  end

  test "no card when no offered language has two forms", %{conn: conn, profile: profile} do
    offer_only(profile, "en", [])

    view = open(conn)

    assert has_element?(view, "[data-testid='booking-languages']")
    refute has_element?(view, @card)
  end

  test "ticking a language with two forms brings the card", %{conn: conn, profile: profile} do
    offer_only(profile, "en", [])
    view = open(conn)

    view |> element("#language-de") |> render_click()

    assert has_element?(view, @card)
  end

  test "the line names the offered languages only", %{conn: conn, profile: profile} do
    with_scoped_config(:tymeslot,
      address_forms: %{"de" => :informal, "es" => :formal, "fr" => :informal}
    )

    offer_only(profile, "en", ["de", "fr"])
    view = open(conn)
    assert has_element?(view, @examples, ~r/^\s*Deutsch: Sie · Français: vous\s*$/)

    choose(view, "informal")
    assert has_element?(view, @examples, ~r/^\s*Deutsch: du · Français: tu\s*$/)
  end

  describe "a host who never chose" do
    test "follows a changed instance default, also after saving a language", %{
      conn: conn,
      profile: profile
    } do
      with_scoped_config(:tymeslot, :booking_address_form, "informal")
      view = open(conn)
      assert chosen?(view, "informal")

      view |> element("[data-testid='make-original-fr']") |> render_click()
      assert %{content_locale: "fr", guest_address_form: nil} = Repo.reload!(profile)

      with_scoped_config(:tymeslot, :booking_address_form, "formal")
      assert conn |> open() |> chosen?("formal")
    end

    test "can choose the form already shown, which then stays", %{conn: conn, profile: profile} do
      with_scoped_config(:tymeslot, :booking_address_form, "informal")
      conn |> open() |> choose("informal")
      assert Repo.reload!(profile).guest_address_form == "informal"

      with_scoped_config(:tymeslot, :booking_address_form, "formal")
      assert conn |> open() |> chosen?("informal")
    end
  end

  describe "a host who chose" do
    test "can go back to following the instance default", %{conn: conn, profile: profile} do
      with_scoped_config(:tymeslot, :booking_address_form, "informal")
      view = open(conn)
      refute has_element?(view, @reset)

      choose(view, "usual")
      assert chosen?(view, "usual")

      view |> element(@reset) |> render_click()

      assert Repo.reload!(profile).guest_address_form == nil
      assert chosen?(view, "informal")
      refute has_element?(view, @reset)

      with_scoped_config(:tymeslot, :booking_address_form, "formal")
      assert conn |> open() |> chosen?("formal")
    end

    test "is offered no way back while the default is the usual form", %{conn: conn} do
      view = open(conn)
      choose(view, "informal")

      assert chosen?(view, "informal")
      refute has_element?(view, @reset)
    end
  end

  test "choosing a form leaves an unset original following the instance's fallback", %{
    conn: conn,
    profile: profile
  } do
    assert Repo.reload!(profile).content_locale == nil

    conn |> open() |> choose("informal")

    assert %{content_locale: nil, guest_address_form: "informal"} = Repo.reload!(profile)
  end

  test "a forged value is refused with a message", %{conn: conn, profile: profile} do
    view = open(conn)

    view
    |> element("#guest-address-form-informal")
    |> render_click(%{"form" => "casual"})

    assert render(view) =~ "Couldn&#39;t save the form of address."
    assert chosen?(view, "usual")
    assert Repo.reload!(profile).guest_address_form == nil
  end
end
