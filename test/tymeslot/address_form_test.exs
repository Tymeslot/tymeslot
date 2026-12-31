defmodule Tymeslot.AddressFormTest do
  use ExUnit.Case, async: true

  @moduletag :i18n

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AddressForm

  setup do
    with_scoped_config(:tymeslot, address_forms: %{"de" => :informal, "es" => :formal})
  end

  describe "put/1 and current/0" do
    test "no form is set until one is put, and nil clears it" do
      assert AddressForm.current() == nil

      assert AddressForm.put(:informal) == :ok
      assert AddressForm.current() == :informal

      assert AddressForm.put(nil) == :ok
      assert AddressForm.current() == nil
    end
  end

  describe "with_form/2" do
    test "runs the function in the form and returns its result" do
      assert AddressForm.with_form(:formal, &AddressForm.current/0) == :formal
      assert AddressForm.current() == nil
    end

    test "restores the outer form" do
      AddressForm.put(:formal)

      assert AddressForm.with_form(nil, &AddressForm.current/0) == nil
      assert AddressForm.current() == :formal
    end

    test "with_form restores the outer form when the function raises" do
      AddressForm.put(:formal)

      assert_raise RuntimeError, "boom", fn ->
        AddressForm.with_form(:informal, fn -> raise "boom" end)
      end

      assert AddressForm.current() == :formal
    end
  end

  describe "alternative/1" do
    test "names the form of a language's second text" do
      assert AddressForm.alternative("de") == :informal
      assert AddressForm.alternative("es") == :formal
      assert AddressForm.alternative("en") == nil
    end
  end

  describe "pronoun/2" do
    test "is the usual word with no form, and in a form the language does not have" do
      assert AddressForm.pronoun("de", nil) == "Sie"
      assert AddressForm.pronoun("de", :formal) == "Sie"
      assert AddressForm.pronoun("es", nil) == "tú"
      assert AddressForm.pronoun("es", :informal) == "tú"
    end

    test "is the second word in the language's second form" do
      assert AddressForm.pronoun("de", :informal) == "du"
      assert AddressForm.pronoun("es", :formal) == "usted"
    end

    test "every language configured with a second form has its words" do
      configured = Application.fetch_env!(:tymeslot, :address_forms)
      assert configured != %{}

      with_scoped_config(:tymeslot, address_forms: configured)

      for {locale, form} <- configured,
          do: assert(AddressForm.pronoun(locale, form) != AddressForm.pronoun(locale, nil))
    end
  end

  describe "second?/0" do
    test "is false with no form set" do
      Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
        refute AddressForm.second?()
      end)
    end

    test "is true only where the form is the current language's second one" do
      AddressForm.put(:informal)

      assert Gettext.with_locale(TymeslotWeb.Gettext, "de", &AddressForm.second?/0)
      refute Gettext.with_locale(TymeslotWeb.Gettext, "es", &AddressForm.second?/0)
      refute Gettext.with_locale(TymeslotWeb.Gettext, "en", &AddressForm.second?/0)
    end
  end
end
