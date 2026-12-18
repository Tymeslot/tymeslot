defmodule Tymeslot.Profiles.PublicLegalLinksTest do
  use Tymeslot.DataCase, async: true

  @moduledoc """
  The links at the foot of a booking page: the organiser's legal links, falling
  back per link to the instance default, and the abuse report link while
  reports are on.
  """
  @moduletag :profiles
  @moduletag :unit

  import Tymeslot.AbuseReportTestHelpers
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
             privacy_policy_url: "https://me.example/privacy",
             report_url: nil
           }
  end

  test "falls back per link" do
    set_defaults(@default_notice, @default_privacy)
    profile = build(:profile, privacy_policy_url: "https://me.example/privacy")

    assert Profiles.public_legal_links(profile) == %{
             legal_notice_url: @default_notice,
             privacy_policy_url: "https://me.example/privacy",
             report_url: nil
           }
  end

  test "nil profile gives the instance defaults" do
    set_defaults(@default_notice, @default_privacy)

    assert Profiles.public_legal_links(nil) == %{
             legal_notice_url: @default_notice,
             privacy_policy_url: @default_privacy,
             report_url: nil
           }
  end

  test "nothing set gives nil for both keys" do
    set_defaults(nil, nil)

    assert Profiles.public_legal_links(build(:profile)) == %{
             legal_notice_url: nil,
             privacy_policy_url: nil,
             report_url: nil
           }
  end

  test "carries the profile's abuse report link while reports are on" do
    set_defaults(nil, nil)
    enable_abuse_reports()

    profile = build(:profile, username: "jo-host", user_id: System.unique_integer([:positive]))

    assert %{report_url: url} = Profiles.public_legal_links(profile)
    assert url =~ ~r{/report/jo-host$}
    assert Profiles.public_legal_links(nil).report_url == nil
  end
end
