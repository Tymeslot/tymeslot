defmodule Tymeslot.LocalesTest do
  use Tymeslot.DataCase, async: true
  @moduletag :utils

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.LocaleTestHelpers

  alias Tymeslot.Locales

  describe "default_locale/0" do
    test "returns configured default locale" do
      with_scoped_config(:tymeslot, :locales, default: "de", supported: [])
      assert Locales.default_locale() == "de"
    end

    test "falls back to 'en' when config key is absent" do
      without_scoped_config(:tymeslot, :locales)
      assert Locales.default_locale() == "en"
    end

    test "falls back to 'en' when default key is missing from locales config" do
      with_scoped_config(:tymeslot, :locales, supported: [])
      assert Locales.default_locale() == "en"
    end
  end

  describe "guest_default_locale/1" do
    setup do
      with_scoped_config(:tymeslot, :locales,
        default: "en",
        supported: [%{code: "en"}, %{code: "de"}, %{code: "fr"}]
      )

      with_scoped_config(:tymeslot, :admin_default_locale, "de")
      with_scoped_config(:tymeslot, :booking_default_locale, "fr")
      :ok
    end

    test "is the host's own language when it is supported" do
      assert Locales.guest_default_locale(%{locale: "de"}) == "de"
    end

    test "is the language the host's browser asked for when they have chosen none" do
      assert Locales.guest_default_locale(%{locale: nil, detected_locale: "de"}) == "de"
    end

    test "is the host's chosen language over the one their browser asked for" do
      assert Locales.guest_default_locale(%{locale: "en", detected_locale: "de"}) == "en"
    end

    test "falls back to the booking pages' language, not the dashboard's" do
      for host <- [%{locale: nil}, %{locale: "kl", detected_locale: "kl"}, nil] do
        assert Locales.guest_default_locale(host) == "fr"
      end
    end
  end

  describe "admin_default_locale/0 and booking_default_locale/0" do
    setup do
      with_scoped_config(:tymeslot, :locales,
        default: "en",
        supported: [%{code: "en"}, %{code: "de"}, %{code: "fr"}]
      )

      :ok
    end

    test "each falls back to the instance default when no override is set" do
      without_scoped_config(:tymeslot, :admin_default_locale)
      without_scoped_config(:tymeslot, :booking_default_locale)

      assert Locales.admin_default_locale() == "en"
      assert Locales.booking_default_locale() == "en"
    end

    test "each returns its own override, independently of the other" do
      with_scoped_config(:tymeslot, :admin_default_locale, "de")
      with_scoped_config(:tymeslot, :booking_default_locale, "fr")

      assert Locales.admin_default_locale() == "de"
      assert Locales.booking_default_locale() == "fr"
    end

    test "an override for one surface leaves the other on the instance default" do
      without_scoped_config(:tymeslot, :admin_default_locale)
      with_scoped_config(:tymeslot, :booking_default_locale, "de")

      assert Locales.admin_default_locale() == "en"
      assert Locales.booking_default_locale() == "de"
    end

    test "a stored code that is no longer supported degrades to the instance default" do
      # The override outlives the language: an admin picks German, a later
      # deploy drops "de" from :supported. Returning "de" here would render
      # untranslated msgids on every unmatched request.
      with_scoped_config(:tymeslot, :admin_default_locale, "de")
      with_scoped_config(:tymeslot, :booking_default_locale, "de")

      with_scoped_config(:tymeslot, :locales,
        default: "en",
        supported: [%{code: "en"}, %{code: "fr"}]
      )

      assert Locales.admin_default_locale() == "en"
      assert Locales.booking_default_locale() == "en"
    end

    test "a non-string override is ignored" do
      with_scoped_config(:tymeslot, :admin_default_locale, :de)

      assert Locales.admin_default_locale() == "en"
    end

    test "the instance default they fall back to is the configured one, not a hardcoded en" do
      with_scoped_config(:tymeslot, :locales,
        default: "fr",
        supported: [%{code: "en"}, %{code: "fr"}]
      )

      without_scoped_config(:tymeslot, :admin_default_locale)
      without_scoped_config(:tymeslot, :booking_default_locale)

      assert Locales.admin_default_locale() == "fr"
      assert Locales.booking_default_locale() == "fr"
    end
  end

  describe "supported_codes/1" do
    test "returns list of locale codes from config" do
      with_scoped_config(:tymeslot, :locales,
        supported: [%{code: "en"}, %{code: "de"}, %{code: "fr"}]
      )

      assert Locales.supported_codes(:admin) == ["en", "de", "fr"]
    end

    test "returns empty list when config key is absent" do
      without_scoped_config(:tymeslot, :locales)
      assert Locales.supported_codes(:admin) == []
      assert Locales.supported_codes(:booking) == []
    end

    test "returns empty list when supported key is missing from locales config" do
      with_scoped_config(:tymeslot, :locales, default: "en")
      assert Locales.supported_codes(:admin) == []
      assert Locales.supported_codes(:booking) == []
    end
  end

  describe "supported/1" do
    test "returns metadata for every supported locale, well-formed" do
      locales = Locales.supported(:booking)

      # Derived from config so adding a locale never requires editing this test.
      refute locales == []

      # The default locale must itself be offered, or the language picker can
      # never render the locale the app falls back to.
      assert Locales.default_locale() in Locales.supported_codes(:admin)

      Enum.each(locales, fn locale ->
        # Each entry carries exactly the three keys callers read: an ISO 639-1
        # language code (with a region only for a regional variant such as
        # pt_PT), the locale's own endonym, and the ISO 3166-1 alpha-3 country
        # code the flag is picked from.
        assert Enum.sort(Map.keys(locale)) == [:code, :country_code, :name]
        assert locale.code =~ ~r/^[a-z]{2}(_[A-Z]{2})?$/
        assert String.trim(locale.name) != ""
        assert Atom.to_string(locale.country_code) =~ ~r/^[a-z]{3}$/
      end)
    end

    test "includes English metadata" do
      english = Enum.find(Locales.supported(:admin), &(&1.code == "en"))

      assert english.name == "English"
      assert english.country_code == :gbr
    end

    test "includes German metadata" do
      german = Enum.find(Locales.supported(:admin), &(&1.code == "de"))

      assert german.name == "Deutsch"
      assert german.country_code == :deu
    end

    test "supported_codes(:admin) lists the configured codes, in configured order" do
      assert Locales.supported_codes(:admin) == [
               "cs",
               "de",
               "en",
               "es",
               "fr",
               "it",
               "pl",
               "pt",
               "pt_PT",
               "uk"
             ]
    end
  end

  describe "booking-only locales" do
    setup :with_booking_only_dutch

    test "the admin tier is the supported list" do
      refute "nl" in Locales.supported_codes(:admin)
      assert Locales.supported(:admin) == Application.get_env(:tymeslot, :locales)[:supported]
    end

    test "the booking tier adds booking-only locales in name order" do
      assert Locales.supported_codes(:booking) ==
               ["cs", "de", "en", "es", "fr", "it", "nl", "pl", "pt", "pt_PT", "uk"]

      assert dutch() in Locales.supported(:booking)
    end

    test "booking_only?/1 names only the booking-only codes" do
      assert Locales.booking_only?("nl")
      refute Locales.booking_only?("de")
      refute Locales.booking_only?("zz")
    end

    test "a booking-only code is acceptable only on the booking surface" do
      assert Locales.acceptable?("nl", :booking)
      refute Locales.acceptable?("nl", :admin)

      assert Locales.acceptable("nl", :booking) == "nl"
      assert Locales.acceptable("nl", :admin) == nil
    end

    test "resolve skips a booking-only candidate on the admin surface" do
      assert Locales.resolve(["nl", "de"], "en", :admin) == "de"
      assert Locales.resolve(["nl", "de"], "en", :booking) == "nl"
    end

    test "an admin default stored as a booking-only code falls back" do
      with_scoped_config(:tymeslot, :admin_default_locale, "nl")
      with_scoped_config(:tymeslot, :booking_default_locale, "nl")

      assert Locales.admin_default_locale() == "en"
      assert Locales.booking_default_locale() == "nl"
    end

    test "the guest default checks the host's language against the booking tier" do
      assert Locales.guest_default_locale(%{locale: "nl"}) == "nl"
    end
  end

  describe "validate_config!/0" do
    test "accepts the shipped config and a well-formed booking-only entry" do
      assert Locales.validate_config!() == :ok

      with_booking_only_dutch(%{})
      assert Locales.validate_config!() == :ok
    end

    test "a code listed in both tiers raises" do
      with_scoped_config(:tymeslot, :locales,
        supported: [%{code: "en", name: "English", country_code: :gbr}],
        booking_only: [%{code: "en", name: "English", country_code: :gbr}],
        default: "en"
      )

      assert_raise ArgumentError, ~r/both supported: and booking_only:/, fn ->
        Locales.validate_config!()
      end
    end

    test "a booking-only default raises" do
      with_scoped_config(:tymeslot, :locales,
        supported: [%{code: "en", name: "English", country_code: :gbr}],
        booking_only: [dutch()],
        default: "nl"
      )

      assert_raise ArgumentError, ~r/default: "nl"/, fn -> Locales.validate_config!() end
    end

    test "a booking-only entry missing a key raises" do
      for missing <- [:code, :name, :country_code] do
        with_scoped_config(:tymeslot, :locales,
          supported: [%{code: "en", name: "English", country_code: :gbr}],
          booking_only: [Map.delete(dutch(), missing)],
          default: "en"
        )

        assert_raise ArgumentError, ~r/booking_only: entry without/, fn ->
          Locales.validate_config!()
        end
      end
    end
  end

  describe "default_locale_for/1 and surface_for_setting/1" do
    test "each surface ends on its own default" do
      with_scoped_config(:tymeslot, :admin_default_locale, "de")
      with_scoped_config(:tymeslot, :booking_default_locale, "fr")

      assert Locales.default_locale_for(:admin) == "de"
      assert Locales.default_locale_for(:booking) == "fr"
    end

    test "each default setting belongs to its own surface" do
      assert Locales.surface_for_setting(:admin_default_locale) == :admin
      assert Locales.surface_for_setting(:booking_default_locale) == :booking
    end
  end

  describe "acceptable?/2" do
    setup do
      with_scoped_config(:tymeslot, :locales,
        supported: [
          %{code: "en", name: "English", country_code: :gbr},
          %{code: "de", name: "Deutsch", country_code: :deu}
        ]
      )

      :ok
    end

    test "accepts supported locale codes" do
      assert Locales.acceptable?("en", :admin)
      assert Locales.acceptable?("de", :admin)
    end

    test "rejects unknown locale codes" do
      refute Locales.acceptable?("zz", :admin)
      refute Locales.acceptable?("zz", :booking)
    end

    test "rejects non-string input" do
      refute Locales.acceptable?(nil, :booking)
      refute Locales.acceptable?(:de, :booking)
    end

    test "accepts the pseudo locale only when pseudo-localisation is enabled" do
      with_scoped_config(:tymeslot, :pseudo_locale_enabled, false)
      refute Locales.acceptable?("pseudo", :admin)
      refute Locales.acceptable?("pseudo", :booking)

      with_scoped_config(:tymeslot, :pseudo_locale_enabled, true)
      assert Locales.acceptable?("pseudo", :admin)
      assert Locales.acceptable?("pseudo", :booking)
    end

    test "pseudo?/1 names the pseudo locale only when pseudo-localisation is enabled" do
      with_scoped_config(:tymeslot, :pseudo_locale_enabled, false)
      refute Locales.pseudo?("pseudo")

      with_scoped_config(:tymeslot, :pseudo_locale_enabled, true)
      assert Locales.pseudo?("pseudo")
      refute Locales.pseudo?("de")
      refute Locales.pseudo?(nil)
    end

    test "the pseudo locale is never a supported locale" do
      with_scoped_config(:tymeslot, :pseudo_locale_enabled, true)
      refute "pseudo" in Locales.supported_codes(:admin)
      refute "pseudo" in Locales.supported_codes(:booking)
    end
  end

  describe "pseudo_enabled?/0" do
    test "reflects the configuration flag" do
      with_scoped_config(:tymeslot, :pseudo_locale_enabled, true)
      assert Locales.pseudo_enabled?()

      with_scoped_config(:tymeslot, :pseudo_locale_enabled, false)
      refute Locales.pseudo_enabled?()
    end

    test "defaults to false when the flag is absent" do
      without_scoped_config(:tymeslot, :pseudo_locale_enabled)
      refute Locales.pseudo_enabled?()
    end
  end

  describe "normalize/1" do
    doctest Tymeslot.Locales, only: [normalize: 1]

    test "keeps a registered region in any spelling and drops any other" do
      for tag <- ["pt-PT", "pt_PT", "PT_pt", " pt-pt "],
          do: assert(Locales.normalize(tag) == "pt_PT")

      assert Locales.normalize("pt-BR") == "pt"
      assert Locales.normalize("DE_at") == "de"
    end

    test "refuses what is not a plausible tag" do
      assert Locales.normalize(nil) == nil
      assert Locales.normalize(String.duplicate("a", 36)) == nil
      assert Locales.normalize(<<0xFF>>) == nil
    end
  end

  describe "bcp47/1" do
    doctest Tymeslot.Locales, only: [bcp47: 1]

    test "writes a regional Gettext code as a BCP 47 tag, every underscore included" do
      assert Locales.bcp47("pt_PT") == "pt-PT"
      assert Locales.bcp47("zh_Hant_TW") == "zh-Hant-TW"
    end

    test "leaves a bare language code as it is" do
      assert Locales.bcp47("pt") == "pt"
    end
  end

  describe "resolve/3" do
    doctest Tymeslot.Locales, only: [resolve: 3]

    test "takes the first acceptable candidate in priority order" do
      assert Locales.resolve(["fr", "de"], "en", :admin) == "fr"
      assert Locales.resolve(["de", "fr"], "en", :admin) == "de"
    end

    test "skips absent and unsupported candidates instead of stopping at them" do
      assert Locales.resolve([nil, "ja", "", "it"], "en", :admin) == "it"
    end

    test "returns the fallback when nothing is acceptable" do
      assert Locales.resolve([nil, "xx"], "uk", :booking) == "uk"
      assert Locales.resolve([], "uk", :booking) == "uk"
    end
  end
end
