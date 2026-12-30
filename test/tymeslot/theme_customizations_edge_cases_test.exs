defmodule Tymeslot.ThemeCustomizationsEdgeCasesTest do
  use Tymeslot.DataCase, async: true
  @moduletag :themes

  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.ThemeCustomizations

  @not_saved "Could not save your theme customisation. Please try again."
  @unavailable "This option is not available for this theme."

  # ---- Color validation consistency ----

  describe "background colour validation" do
    test "apply_option rejects rgb() color values" do
      user = insert(:user)
      {:ok, profile} = Profiles.get_or_create_profile(user.id)

      result =
        ThemeCustomizations.apply_option(profile.id, "1", :background, %{
          "field" => "color",
          "value" => "rgb(255,0,0)"
        })

      assert {:error, @not_saved} = result
    end

    test "apply_option rejects named colors" do
      user = insert(:user)
      {:ok, profile} = Profiles.get_or_create_profile(user.id)

      result =
        ThemeCustomizations.apply_option(profile.id, "1", :background, %{
          "field" => "color",
          "value" => "transparent"
        })

      assert {:error, @not_saved} = result
    end

    test "apply_option saves a 3-digit hex as lower-case #rrggbb" do
      user = insert(:user)
      {:ok, profile} = Profiles.get_or_create_profile(user.id)

      assert {:ok, customization} =
               ThemeCustomizations.apply_option(profile.id, "1", :background, %{
                 "field" => "color",
                 "value" => "#FFF"
               })

      assert customization.settings["background_value"] == "#ffffff"

      assert ThemeCustomizations.get_by_profile_and_theme(profile.id, "1").settings[
               "background_value"
             ] == "#ffffff"
    end

    test "apply_option rejects the #RRGGBBAA alpha form" do
      user = insert(:user)
      {:ok, profile} = Profiles.get_or_create_profile(user.id)

      assert {:error, @not_saved} =
               ThemeCustomizations.apply_option(profile.id, "1", :background, %{
                 "field" => "color",
                 "value" => "#ff550080"
               })
    end

    test "apply_option accepts valid #RRGGBB color" do
      user = insert(:user)
      {:ok, profile} = Profiles.get_or_create_profile(user.id)

      result =
        ThemeCustomizations.apply_option(profile.id, "1", :background, %{
          "field" => "color",
          "value" => "#FF5500"
        })

      assert {:ok, customization} = result
      assert customization.settings["background_value"] == "#ff5500"
    end
  end

  # ---- Unknown theme on the write path ----

  describe "unknown theme" do
    test "apply_option rejects a background change for an unknown theme_id" do
      user = insert(:user)
      {:ok, profile} = Profiles.get_or_create_profile(user.id)

      result =
        ThemeCustomizations.apply_option(profile.id, "999", :background, %{
          "field" => "gradient",
          "value" => "gradient_1"
        })

      assert {:error, @unavailable} = result
    end

    test "apply_option rejects a scheme change for an unknown theme_id" do
      user = insert(:user)
      {:ok, profile} = Profiles.get_or_create_profile(user.id)

      result =
        ThemeCustomizations.apply_option(profile.id, "999", :palette, %{
          "field" => "scheme",
          "value" => "purple"
        })

      assert {:error, @unavailable} = result
    end
  end

  # ---- Cascade delete ----

  describe "cascade delete when profile is deleted" do
    test "customizations are removed from DB when profile is deleted" do
      user = insert(:user)
      {:ok, profile} = Profiles.get_or_create_profile(user.id)

      {:ok, customization} =
        ThemeCustomizations.upsert_theme_customization(profile.id, "1", %{
          "color_scheme" => "default",
          "background_type" => "gradient",
          "background_value" => "gradient_1"
        })

      # The customization exists before deletion
      assert ThemeCustomizations.get_by_profile_and_theme(profile.id, "1").id == customization.id

      # Delete the profile — cascade should remove customizations
      Repo.delete!(profile)

      # Customization must no longer exist
      assert ThemeCustomizations.get_by_profile_and_theme(profile.id, "1") == nil
    end
  end
end
