defmodule TymeslotWeb.Gettext.AddressFormInterpolationTest do
  @moduledoc """
  The `<<first|second>>` marker, through a backend compiled over fixture
  catalogues: German, whose second text is the informal one, and Spanish, whose
  second text is the formal one.
  """
  use ExUnit.Case, async: true

  @moduletag :i18n

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AddressForm
  alias TymeslotWeb.Gettext.AddressFormInterpolation

  defmodule Backend do
    use Gettext.Backend,
      otp_app: :tymeslot,
      priv: "test/support/fixtures/gettext_address_form",
      split_module_by: [:locale, :domain],
      interpolation: AddressFormInterpolation
  end

  setup do
    with_scoped_config(:tymeslot, address_forms: %{"de" => :informal, "es" => :formal})
  end

  defp booking(msgid, bindings \\ %{}), do: Gettext.dgettext(Backend, "booking", msgid, bindings)

  defp in_locale(locale, fun), do: Gettext.with_locale(locale, fun)

  defp yours(locale),
    do: in_locale(locale, fn -> booking("Your booking, %{name}", %{name: "Ada"}) end)

  describe "the form chosen for the process" do
    test "with no form set each language shows its first text" do
      assert yours("de") == "Ihre Buchung, Ada"
      assert yours("es") == "Tu reserva, Ada"
    end

    test "the informal form changes German only" do
      AddressForm.put(:informal)

      assert yours("de") == "Deine Buchung, Ada"
      assert yours("es") == "Tu reserva, Ada"
    end

    test "the formal form changes Spanish only" do
      AddressForm.put(:formal)

      assert yours("de") == "Ihre Buchung, Ada"
      assert yours("es") == "Su reserva, Ada"
    end

    test "changing locale inside one form picks per language" do
      AddressForm.put(:informal)

      in_locale("de", fn ->
        assert booking("Choose a time") == "Wähle eine Zeit"
        assert in_locale("es", fn -> booking("Choose a time") end) == "Elige una hora"
        assert booking("Choose a time") == "Wähle eine Zeit"
      end)
    end
  end

  describe "what the marker may hold" do
    test "a plural takes its own marker" do
      plural = fn count ->
        in_locale("de", fn ->
          Gettext.dngettext(
            Backend,
            "booking",
            "You have one booking",
            "You have %{count} bookings",
            count
          )
        end)
      end

      assert plural.(1) == "Sie haben eine Buchung"
      assert plural.(3) == "Sie haben 3 Buchungen"

      AddressForm.put(:informal)

      assert plural.(1) == "Du hast eine Buchung"
      assert plural.(3) == "Du hast 3 Buchungen"
    end

    test "a placeholder inside a marker is filled" do
      thanks = fn ->
        in_locale("de", fn -> booking("Thank you, %{name}", %{name: "Ada"}) end)
      end

      assert thanks.() == "Wir danken Ihnen, Ada"

      AddressForm.put(:informal)

      assert thanks.() == "Danke dir, Ada"
    end

    test "a value containing a marker is printed as typed" do
      AddressForm.put(:informal)

      assert in_locale("de", fn -> booking("Your booking, %{name}", %{name: "<<x|y>>"}) end) ==
               "Deine Buchung, <<x|y>>"
    end

    test "an untranslated msgid is not searched for markers" do
      AddressForm.put(:informal)

      assert in_locale("de", fn -> booking("Untranslated <<a|b>>") end) == "Untranslated <<a|b>>"
    end
  end

  describe "split!/1" do
    test "a msgstr with no marker reads the same in both forms" do
      assert AddressFormInterpolation.split!("a | b > c") == {"a | b > c", "a | b > c"}
    end

    test "gives both texts, with any number of markers" do
      assert AddressFormInterpolation.split!("<<Ihr|Dein>> Termin: <<Sie|du>>.") ==
               {"Ihr Termin: Sie.", "Dein Termin: du."}
    end

    test "either side may be empty" do
      assert AddressFormInterpolation.split!("<<a|>>") == {"a", ""}
      assert AddressFormInterpolation.split!("<<|b>>") == {"", "b"}
    end

    test "a marker may end in a tag" do
      assert AddressFormInterpolation.split!("<<<b>Ihr</b>|<b>Dein</b>>>") ==
               {"<b>Ihr</b>", "<b>Dein</b>"}
    end

    for msgstr <- [
          "<<a",
          "<<a|b",
          "a>>",
          "<<a>>",
          "<<a|b|c>>",
          "<<a|<<b|c>>>>",
          "<<a<<|b>>",
          "a>>>>"
        ] do
      test "refuses #{msgstr}, quoting it" do
        error =
          assert_raise CompileError, fn ->
            AddressFormInterpolation.split!(unquote(msgstr))
          end

        assert Exception.message(error) =~ inspect(unquote(msgstr))
      end
    end
  end
end
