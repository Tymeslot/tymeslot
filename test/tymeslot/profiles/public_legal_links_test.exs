defmodule Tymeslot.Profiles.PublicLegalLinksTest do
  use Tymeslot.DataCase, async: true

  @moduledoc """
  The legal links a booking page shows: the organiser's own, falling back per
  link to the instance default.
  """
  @moduletag :profiles
  @moduletag :unit

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Profiles

  @default_notice "https://instance.example/notice"
  @default_privacy "https://instance.example/privacy"

  defp set_defaults(notice, privacy) do
    with_scoped_config(:tymeslot,
      booking_legal_notice_url: notice,
      booking_privacy_policy_url: privacy
    )
  end

  test "returns the profile's links" do
    set_defaults(@default_notice, @default_privacy)

    profile =
      build(:profile,
        legal_notice_url: "https://me.example/impressum",
        privacy_policy_url: "https://me.example/privacy"
      )

    assert Profiles.public_legal_links(profile) == %{
             legal_notice_url: "https://me.example/impressum",
             privacy_policy_url: "https://me.example/privacy"
           }
  end

  test "falls back per link" do
    set_defaults(@default_notice, @default_privacy)
    profile = build(:profile, privacy_policy_url: "https://me.example/privacy")

    assert Profiles.public_legal_links(profile) == %{
             legal_notice_url: @default_notice,
             privacy_policy_url: "https://me.example/privacy"
           }
  end

  test "nil profile gives the instance defaults" do
    set_defaults(@default_notice, @default_privacy)

    assert Profiles.public_legal_links(nil) == %{
             legal_notice_url: @default_notice,
             privacy_policy_url: @default_privacy
           }
  end

  test "nothing set gives nil for both keys" do
    set_defaults(nil, nil)

    assert Profiles.public_legal_links(build(:profile)) == %{
             legal_notice_url: nil,
             privacy_policy_url: nil
           }
  end
end
