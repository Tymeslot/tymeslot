defmodule Tymeslot.Profiles.GuestAddressTest do
  use Tymeslot.DataCase, async: true

  @moduletag :profiles

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.GuestAddress

  defp instance_default(value),
    do: with_scoped_config(:tymeslot, :booking_address_form, value)

  defp host(attrs), do: insert(:profile, attrs)

  describe "instance_default/0" do
    test "an unset setting is each language's usual form" do
      without_scoped_config(:tymeslot, :booking_address_form)

      assert GuestAddress.instance_default() == nil
    end

    test "reads the three stored values" do
      for {stored, form} <- [{"usual", nil}, {"informal", :informal}, {"formal", :formal}] do
        instance_default(stored)

        assert GuestAddress.instance_default() == form
      end
    end

    test "an unknown stored value reads as usual" do
      instance_default("casual")

      assert GuestAddress.instance_default() == nil
    end
  end

  test "default_for/1 is the instance default for guests and none for the app" do
    instance_default("informal")

    assert GuestAddress.default_for(:booking) == :informal
    assert GuestAddress.default_for(:admin) == nil
  end

  describe "of_profile/1 and for_host/1" do
    test "a host's own choice wins over the instance default" do
      instance_default("informal")
      formal = host(guest_address_form: "formal")
      usual = host(guest_address_form: "usual")

      assert GuestAddress.of_profile(formal) == :formal
      assert GuestAddress.for_host(formal.user_id) == :formal
      assert GuestAddress.of_profile(usual) == nil
      assert GuestAddress.for_host(usual.user_id) == nil
    end

    test "a host who never chose follows the instance default" do
      profile = host([])

      for {stored, form} <- [{"informal", :informal}, {"formal", :formal}] do
        instance_default(stored)

        assert GuestAddress.of_profile(profile) == form
        assert GuestAddress.for_host(profile.user_id) == form
      end
    end

    test "an unknown host gets the instance default" do
      instance_default("informal")
      deleted = host(guest_address_form: "formal")
      Repo.delete!(deleted.user)

      assert GuestAddress.for_host(deleted.user_id) == :informal
      assert GuestAddress.for_host(nil) == :informal
      assert GuestAddress.of_profile(nil) == :informal
    end

    test "a plain map without the key follows the instance default" do
      instance_default("formal")

      assert GuestAddress.of_profile(%{username: "demo"}) == :formal
    end

    test "an unknown stored value reads as usual" do
      instance_default("informal")

      assert GuestAddress.of_profile(%{guest_address_form: "casual"}) == nil
      assert GuestAddress.chosen(%{guest_address_form: "casual"}) == "usual"
    end
  end

  describe "chosen/1" do
    test "is the host's own choice, else the instance default's" do
      instance_default("informal")

      assert GuestAddress.chosen(%{guest_address_form: "formal"}) == "formal"
      assert GuestAddress.chosen(%{guest_address_form: "usual"}) == "usual"
      assert GuestAddress.chosen(%{guest_address_form: nil}) == "informal"
      assert GuestAddress.chosen(nil) == "informal"
    end

    test "is usual when neither the host nor the instance chose" do
      without_scoped_config(:tymeslot, :booking_address_form)

      assert GuestAddress.chosen(%{}) == "usual"
    end
  end

  describe "Profiles.update_guest_address/2" do
    test "saves the form, which can be set back to unset, and nothing else" do
      profile = host(content_locale: nil)

      assert {:ok, saved} =
               Profiles.update_guest_address(profile, %{
                 guest_address_form: "informal",
                 content_locale: "de"
               })

      assert %{guest_address_form: "informal", content_locale: nil} = Repo.reload!(profile)

      assert {:ok, _cleared} = Profiles.update_guest_address(saved, %{guest_address_form: nil})
      assert Repo.reload!(profile).guest_address_form == nil
    end

    test "rejects an unknown form" do
      profile = host([])

      assert {:error, changeset} =
               Profiles.update_guest_address(profile, %{guest_address_form: "casual"})

      assert errors_on(changeset).guest_address_form == ["is invalid"]
      assert Repo.reload!(profile).guest_address_form == nil
    end
  end
end
