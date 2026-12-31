defmodule Tymeslot.AppSettings.AppSettingsSchemaTest do
  use Tymeslot.DataCase, async: true

  @moduletag :database
  @moduletag :schema

  alias Ecto.Changeset
  alias Tymeslot.AppSettings.AppSettingsSchema
  alias Tymeslot.Locales

  describe "changeset/2 locale default validation" do
    test "accepts a supported locale code for each surface" do
      changeset =
        AppSettingsSchema.changeset(%AppSettingsSchema{}, %{
          admin_default_locale: "de",
          booking_default_locale: "fr"
        })

      assert changeset.valid?
      assert Changeset.get_change(changeset, :admin_default_locale) == "de"
      assert Changeset.get_change(changeset, :booking_default_locale) == "fr"
    end

    test "rejects a locale code this install does not support" do
      changeset =
        AppSettingsSchema.changeset(%AppSettingsSchema{}, %{admin_default_locale: "zz"})

      refute changeset.valid?
      assert "is not a supported language" in errors_on(changeset).admin_default_locale
    end

    test "rejects a well-formed code that is simply not in the supported set" do
      # "ja" is a real locale and would pass any format check; only the
      # configured set can reject it.
      refute "ja" in Locales.supported_codes(:booking)

      changeset =
        AppSettingsSchema.changeset(%AppSettingsSchema{}, %{booking_default_locale: "ja"})

      refute changeset.valid?
    end

    test "accepts nil, which clears the override" do
      changeset =
        AppSettingsSchema.changeset(
          %AppSettingsSchema{admin_default_locale: "de"},
          %{admin_default_locale: nil}
        )

      assert changeset.valid?
      assert Changeset.get_change(changeset, :admin_default_locale) == nil
    end

    test "a blank submission clears the override rather than storing an empty string" do
      changeset =
        AppSettingsSchema.changeset(
          %AppSettingsSchema{booking_default_locale: "fr"},
          %{booking_default_locale: "  "}
        )

      assert changeset.valid?
      assert Changeset.get_change(changeset, :booking_default_locale) == nil
    end
  end

  describe "changeset/2 booking_address_form validation" do
    test "accepts each of the three forms" do
      for form <- ["usual", "informal", "formal"] do
        changeset =
          AppSettingsSchema.changeset(%AppSettingsSchema{}, %{booking_address_form: form})

        assert changeset.valid?
        assert Changeset.get_change(changeset, :booking_address_form) == form
      end
    end

    test "rejects any other value" do
      changeset =
        AppSettingsSchema.changeset(%AppSettingsSchema{}, %{booking_address_form: "casual"})

      assert errors_on(changeset).booking_address_form == ["is invalid"]
    end

    test "a blank submission clears the override" do
      changeset =
        AppSettingsSchema.changeset(
          %AppSettingsSchema{booking_address_form: "formal"},
          %{booking_address_form: ""}
        )

      assert changeset.valid?
      assert Changeset.fetch_change(changeset, :booking_address_form) == {:ok, nil}
    end
  end

  describe "changeset/2 email_brand_name validation" do
    test "rejects a name over the 60-character display cap" do
      changeset =
        AppSettingsSchema.changeset(%AppSettingsSchema{}, %{
          email_brand_name: String.duplicate("a", 61)
        })

      refute changeset.valid?
      assert "should be at most 60 character(s)" in errors_on(changeset).email_brand_name
    end

    test "counts the cap in codepoints, so composed emoji cannot outgrow the column" do
      # Forty family emoji are forty graphemes but 280 codepoints, more than the
      # varchar(255) column holds.
      name = String.duplicate("👨‍👩‍👧‍👦", 40)

      changeset =
        AppSettingsSchema.changeset(%AppSettingsSchema{}, %{email_brand_name: name})

      refute changeset.valid?
      assert "should be at most 60 character(s)" in errors_on(changeset).email_brand_name
    end

    test "accepts a name within the cap" do
      changeset =
        AppSettingsSchema.changeset(%AppSettingsSchema{}, %{email_brand_name: "Beaver Dental"})

      assert changeset.valid?
    end
  end
end
