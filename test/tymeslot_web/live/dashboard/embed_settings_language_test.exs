defmodule TymeslotWeb.Live.Dashboard.EmbedSettingsLanguageTest do
  @moduledoc """
  The embed settings' language picker lists the languages the organiser's
  booking page is offered in, and refuses any other; and the live preview
  names the chosen embed type in the dashboard's language.
  """
  use TymeslotWeb.ConnCase, async: true

  @moduletag :live
  @moduletag :i18n

  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.Factory

  alias Tymeslot.Profiles

  setup do
    user = insert(:user, onboarding_completed_at: DateTime.utc_now())

    profile =
      insert(:profile, user: user, username: "embed-language-user", allowed_embed_domains: [])

    conn = build_conn() |> init_test_session(%{}) |> log_in_user(user)
    {:ok, conn: conn, profile: profile}
  end

  test "the language picker offers Dutch while the organiser's booking page does", %{
    conn: conn,
    profile: profile
  } do
    {:ok, view, _html} = live(conn, "/dashboard/embed")
    assert has_element?(view, "select#embed-language option[value='nl']", "Nederlands")

    view
    |> element("form[phx-change='update_customisation']")
    |> render_change(%{"customise" => %{"locale" => "nl"}})

    assert render(view) =~ "data-locale=&quot;nl&quot;"

    {:ok, _profile} =
      Profiles.update_booking_languages(profile, %{
        translation_locales: ["de"],
        offer_all_locales: false
      })

    {:ok, view, _html} = live(conn, "/dashboard/embed")
    assert has_element?(view, "select#embed-language option[value='de']")
    refute has_element?(view, "select#embed-language option[value='nl']")

    # A tampered payload naming it is refused like any language not offered.
    view
    |> element("form[phx-change='update_customisation']")
    |> render_change(%{"customise" => %{"locale" => "nl"}})

    refute render(view) =~ "data-locale=&quot;nl&quot;"
  end

  test "the preview names the chosen embed type in the dashboard's language" do
    user = insert(:user, onboarding_completed_at: DateTime.utc_now(), locale: "de")
    insert(:profile, user: user, username: "embed-preview-user", allowed_embed_domains: [])
    conn = build_conn() |> init_test_session(%{}) |> log_in_user(user)

    {:ok, view, _html} = live(conn, "/dashboard/embed")

    for {type, title} <- [
          {"inline", "Inline-Einbettung"},
          {"popup", "Popup-Modal"},
          {"link", "Direkter Link"},
          {"floating", "Schwebender Button"}
        ] do
      view
      |> element("[phx-click='select_embed_type'][phx-value-type='#{type}']")
      |> render_click()

      assert has_element?(view, "#embed-preview-type", title)
    end
  end
end
