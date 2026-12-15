defmodule Tymeslot.Emails.HostAccentTest do
  @moduledoc "Whose colour a scheduling email is drawn in."

  use Tymeslot.DataCase, async: true

  @moduletag :emails

  import Tymeslot.Factory

  alias Tymeslot.Emails.HostAccent

  setup do
    user = insert(:user)
    %{user: user, profile: insert(:profile, user: user, booking_theme: "1")}
  end

  test "the custom colour of the theme the host's page uses", %{user: user, profile: profile} do
    insert(:theme_customization, profile: profile, theme_id: "1", custom_palette_seed: "#7c3aed")
    insert(:theme_customization, profile: profile, theme_id: "2", custom_palette_seed: "#e11d48")

    assert HostAccent.for_resource(%{organizer_user_id: user.id}) == "#7c3aed"
  end

  test "a meeting booked through a booking page takes that page's colour", %{
    user: user,
    profile: profile
  } do
    page = insert(:booking_page, profile: profile, booking_theme: "2")
    insert(:theme_customization, profile: profile, theme_id: "1", custom_palette_seed: "#7c3aed")

    insert(:theme_customization,
      profile: profile,
      booking_page_id: page.id,
      theme_id: "2",
      custom_palette_seed: "#e11d48"
    )

    through_page = %{organizer_user_id: user.id, booking_page_id: page.id}
    assert HostAccent.for_resource(through_page) == "#e11d48"
    assert HostAccent.for_resource(%{through_page | booking_page_id: nil}) == "#7c3aed"
  end

  test "another host's booking page never lends its colour", %{user: user} do
    foreign = insert(:booking_page, booking_theme: "1")

    insert(:theme_customization,
      profile: foreign.profile,
      booking_page_id: foreign.id,
      theme_id: "1",
      custom_palette_seed: "#e11d48"
    )

    refute HostAccent.for_resource(%{organizer_user_id: user.id, booking_page_id: foreign.id})
  end

  test "nothing for a preset scheme, an uncustomised page or no host", %{
    user: user,
    profile: profile
  } do
    refute HostAccent.for_resource(%{organizer_user_id: user.id})

    insert(:theme_customization, profile: profile, theme_id: "1", color_scheme: "purple")
    refute HostAccent.for_resource(%{organizer_user_id: user.id})

    refute HostAccent.for_resource(%{organizer_user_id: nil})
    refute HostAccent.for_resource(%{})
    refute HostAccent.for_resource(%{organizer_user_id: insert(:user).id})
  end
end
