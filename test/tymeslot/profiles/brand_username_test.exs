defmodule Tymeslot.Profiles.BrandUsernameTest do
  @moduledoc """
  A username is the path of a public booking page and names the sender of
  its emails, so a new one may not pass for a well-known brand's. An
  instance can turn that off, a username held before its brand was listed
  keeps working, and an operator can grant a brand its own name.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :profiles

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.BrandNames
  alias Tymeslot.Profiles.ReservedWordFile
  alias Tymeslot.Profiles.Settings
  alias Tymeslot.Profiles.Usernames
  alias Tymeslot.Security.FieldValidators.UsernameValidator

  @lists Path.expand("../../../priv/reserved_usernames", __DIR__)

  describe "tier 1: brands phishing pages imitate" do
    test "a brand is refused as the whole username, however it is split or spelt" do
      for username <-
            ~w(paypal pay-pal paypa1 PayPal rnicrosoft m1crosoft t-mobile tmobile revolut dhl ing) do
        assert BrandNames.impersonates?(username), "#{username} should be refused"
      end
    end

    test "a brand inside a longer word, or beside an ordinary word, is free" do
      for username <-
            ~w(svenmoore simonzoe amazonia amazon-river emma-tesco mypaypal vet-mobile
               revolution-fitness redditch-physio multicloud coaching anna-coaching startups-hub
               ai-cloud open-air-yoga web-expert fresh-approach fine-cooking simply-bookkeeping) do
        refute BrandNames.impersonates?(username), "#{username} should be free"
      end
    end

    test "a brand that is an everyday word or a place is refused only as the whole username" do
      for username <- ~w(square ups sabadell) do
        assert BrandNames.impersonates?(username), "#{username} should be refused"
      end

      for username <- ~w(green-square start-ups pop-ups follow-ups meet-ups sabadell-fisio) do
        refute BrandNames.impersonates?(username), "#{username} should be free"
      end
    end

    test "a 1 may stand for an i as well as an l, while i and l stay apart" do
      assert BrandNames.impersonates?("1cloud")
      refute BrandNames.impersonates?("lcloud")
    end
  end

  describe "tier 2: well-known companies, matched only as the whole username" do
    test "the company's name is refused, in any spelling" do
      for username <- ~w(target shell sh3ll t-a-r-g-e-t siemens) do
        assert BrandNames.impersonates?(username), "#{username} should be refused"
      end
    end

    test "the same word inside a longer username is free" do
      for username <- ~w(target-practice shell-beach-cafe) do
        refute BrandNames.impersonates?(username), "#{username} should be free"
      end
    end

    test "first names, places and everyday words are not taken for companies" do
      for username <- ~w(natalie chloe elisa rafael metro delta mango united zurich newyork) do
        refute BrandNames.impersonates?(username), "#{username} should be free"
      end
    end
  end

  describe "tier 3: a brand joined to impersonation words" do
    test "a curated brand is refused with an impersonation, shop or country word set apart" do
      for username <-
            ~w(paypa1-help my-paypal my-paypal-desk pay-pal-desk dhl-parcels parcels_dhl
               reddit-login tmobile-help 1cloud-login revolut-uk) do
        assert BrandNames.impersonates?(username), "#{username} should be refused"
      end
    end

    test "the platform's own name is refused however it is spelt or joined" do
      for username <- ~w(tymes1ot tymeslot-support tymeslotsupport secure-login-tymeslot) do
        assert BrandNames.impersonates?(username), "#{username} should be refused"
      end
    end

    test "a company is refused with an impersonation word set apart, before, after or both" do
      for username <- ~w(target-support shell-billing secure-login-target siemens_login) do
        assert BrandNames.impersonates?(username), "#{username} should be refused"
      end
    end

    test "a curated brand is refused with a number set apart or glued on" do
      for username <- ~w(paypal-2 paypal24 2paypal ebay-uk-24) do
        assert BrandNames.impersonates?(username), "#{username} should be refused"
      end
    end

    test "a company is free with a number" do
      for username <- ~w(target-24 shell-1 target2) do
        refute BrandNames.impersonates?(username), "#{username} should be free"
      end
    end

    test "a company is free with a shop, bank or country word, or a word glued on" do
      for username <- ~w(target-store shell-card target-uk siemens-shop targetsupport) do
        refute BrandNames.impersonates?(username), "#{username} should be free"
      end
    end

    test "a curated brand is refused with a shop, bank or country word glued on" do
      for username <- ~w(ebaystore klarnacard revolutsupport secureebaylogin) do
        assert BrandNames.impersonates?(username), "#{username} should be refused"
      end
    end

    test "a brand matched only as the whole username is never joined" do
      for username <-
            ~w(visa-help visa-services spectrum-support spectrumcare ideal-care
               ledger-accounts online-booking booking-online) do
        refute BrandNames.impersonates?(username), "#{username} should be free"
      end
    end

    test "those words with anything but a brand are free" do
      for username <-
            ~w(anna-bank flower-shop the-shop coffee-shop book-store anna-pay my-card
               mobile-app id-photo bank-holiday workshop barbershop bookstore restore
               postcard riverbank foodbank storefront cardio payroll border deltacare
               mangoshop unitedcare zenith-care metro-team fischer-de) do
        refute BrandNames.impersonates?(username), "#{username} should be free"
      end
    end

    test "short words glued into ordinary ones are not read as a brand and an affix" do
      # `us` + `ing`, `account` + `ing`, `de` + `lays`, `es` + `tate`.
      for username <- ~w(using accounting delays estate helping staffing) do
        refute BrandNames.impersonates?(username), "#{username} should be free"
      end
    end
  end

  test "ordinary names are free" do
    for username <-
          ~w(john-smith anna-coaching dr-anna-kowalska yoga-with-anna massage-therapy) do
      refute BrandNames.impersonates?(username), "#{username} should be free"
    end
  end

  describe "the list files" do
    test "every phishing target is lowercase letters and digits, in one section only" do
      sections = ReservedWordFile.sections!(Path.join(@lists, "phishing_targets.txt"))
      names = sections |> Map.values() |> List.flatten()

      assert Enum.sort(Map.keys(sections)) == ["affixed", "exact"]
      assert Enum.reject(names, &(&1 =~ ~r/\A[a-z0-9]+\z/)) == []
      assert names -- Enum.uniq(names) == []
    end

    test "the generated company list is substantial and holds no name under four characters" do
      names = ReservedWordFile.words!(Path.join(@lists, "wikidata_brands.txt"))

      assert length(names) > 3000
      assert Enum.filter(names, &(String.length(&1) < 4)) == []
    end

    test "every extra system word is a username someone could otherwise choose" do
      words = ReservedWordFile.words!(Path.join(@lists, "system_words.txt"))

      assert words != []
      assert Enum.reject(words, &(UsernameValidator.validate(&1) == :ok)) == []
    end
  end

  describe "choosing a username" do
    setup do
      %{profile: insert(:profile, username: "brand-sarah")}
    end

    test "a brand is refused as reserved", %{profile: profile} do
      assert Profiles.username_status(profile, "paypal") == :reserved

      assert {:error, "This username is reserved"} =
               Profiles.change_username(profile, "paypa1-help")

      assert reload(profile).username == "brand-sarah"
    end

    test "with brand protection off, a brand can be chosen", %{profile: profile} do
      with_scoped_config(:tymeslot, :reserve_brand_usernames, false)

      assert Profiles.username_status(profile, "paypal") == :ok
      assert {:ok, %{username: "paypal"}} = Profiles.change_username(profile, "paypal")
    end

    test "with brand protection off, system words stay reserved", %{profile: profile} do
      with_scoped_config(:tymeslot, :reserve_brand_usernames, false)

      assert {:error, "This username is reserved"} = Profiles.change_username(profile, "admin")
      # From the extended system word list.
      assert {:error, "This username is reserved"} =
               Profiles.change_username(profile, "webmaster")
    end

    test "a suggested username never names a brand" do
      user = insert(:user)

      refute Profiles.suggest_username("PayPal", user.id) =~ "paypal"
    end
  end

  describe "a brand username held before it was listed" do
    setup do
      %{profile: insert(:profile, username: "paypal", full_name: "Pay Pal")}
    end

    test "is kept when the rest of the profile is saved", %{profile: profile} do
      assert {:ok, saved} =
               Settings.update_basic_settings(profile, %{
                 "full_name" => "Pat Pal",
                 "username" => "paypal"
               })

      assert saved.full_name == "Pat Pal"
      assert reload(profile).username == "paypal"
      assert Profiles.username_status(profile, "paypal") == :unchanged
    end
  end

  describe "an operator's grant" do
    setup do
      %{profile: insert(:profile, username: "acme-sarah")}
    end

    test "gives a brand name to the account that owns it", %{profile: profile} do
      assert {:ok, %{username: "paypal"}} = Usernames.grant(profile, "paypal")
      assert reload(profile).username == "paypal"
    end

    test "still refuses a system word", %{profile: profile} do
      assert {:error, "This username is reserved"} = Usernames.grant(profile, "admin")
      assert reload(profile).username == "acme-sarah"
    end

    test "still refuses a username another profile holds", %{profile: profile} do
      insert(:profile, username: "target")

      assert {:error, changeset} = Usernames.grant(profile, "target")
      assert Profiles.username_error(changeset) == :taken
      assert reload(profile).username == "acme-sarah"
    end

    test "spends none of the user's username changes", %{profile: profile} do
      for name <- ~w(paypal shell target paypal-support dhl netflix) do
        assert {:ok, _granted} = Usernames.grant(reload(profile), name)
      end

      # Six changes of the user's own would have used up the allowance.
      assert {:ok, %{username: "acme-sarah"}} =
               Profiles.change_username(reload(profile), "acme-sarah")
    end
  end

  defp reload(profile), do: Profiles.get_profile(profile.user_id)
end
