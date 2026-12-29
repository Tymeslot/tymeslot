defmodule TymeslotWeb.Gettext.CompletenessAddressFormTest do
  @moduledoc """
  The form-of-address gates of `Tymeslot.GettextCompletenessCase`, over a fixture
  directory with one guest domain (`booking`), one host domain
  (`dashboard_common`) and two languages with a second form (`de`, `es`).
  """
  use ExUnit.Case, async: true

  alias Tymeslot.GettextCompletenessCase.AddressForms
  alias Tymeslot.GettextCompletenessCase.Catalogue

  @moduletag :i18n
  @moduletag :utils
  @fixture Path.expand("../../support/fixtures/gettext_address_form", __DIR__)
  @domains ["booking", "dashboard_common"]

  # Each test works on its own copy, so a test can break the catalogues freely.
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    File.cp_r!(@fixture, tmp_dir)
    {:ok, path: tmp_dir}
  end

  defp load(path, opts \\ []) do
    Catalogue.load(
      path,
      @domains,
      Keyword.merge(
        [
          booking_only_domains: ["booking"],
          admin_locales: ["en", "de", "es"],
          booking_only_locales: [],
          address_form_locales: ["de", "es"]
        ],
        opts
      )
    )
  end

  defp po(path, locale, domain), do: Path.join([path, locale, "LC_MESSAGES", "#{domain}.po"])

  defp edit(path, locale, domain, from, to) do
    file = po(path, locale, domain)
    content = File.read!(file)
    assert content =~ from
    File.write!(file, String.replace(content, from, to))
  end

  defp write(path, locale, entries) do
    File.mkdir_p!(Path.dirname(po(path, locale, "booking")))

    File.write!(po(path, locale, "booking"), """
    msgid ""
    msgstr ""
    "Language: #{locale}\\n"
    "Plural-Forms: nplurals=2; plural=(n != 1);\\n"

    #{entries}
    """)
  end

  test "the fixture passes every gate", %{path: path} do
    catalogues = load(path)

    assert AddressForms.unmarked(catalogues) == []
    assert AddressForms.outside_markers(catalogues) == []
    assert AddressForms.in_second_text(catalogues) == []
    assert AddressForms.in_first_text(catalogues) == []
    assert AddressForms.partly_marked_plurals(catalogues) == []
    assert AddressForms.uneven_spacing(catalogues) == []
    assert AddressForms.marked_and_commented(catalogues) == []
    assert AddressForms.misplaced(catalogues) == []
    assert Catalogue.untranslated(catalogues) == []
    assert Catalogue.placeholder_mismatches(catalogues) == []
    assert Catalogue.plural_count_mismatches(catalogues) == []
  end

  describe "an entry that addresses the reader" do
    test "needs a marker when its English says your", %{path: path} do
      edit(path, "de", "booking", "<<Ihre|Deine>> Buchung", "Buchung")

      assert AddressForms.unmarked(load(path)) == ["de/booking: Your booking, %{name}"]
    end

    test "needs a marker when its English says please", %{path: path} do
      edit(path, "es", "booking", "<<Espera|Espere>>", "Espera")

      assert AddressForms.unmarked(load(path)) == ["es/booking: Please wait"]
    end

    test "is found by the English of its plural too", %{path: path} do
      write(path, "de", """
      msgid "One booking"
      msgid_plural "All %{count} of yours"
      msgstr[0] "Eine Buchung"
      msgstr[1] "Alle %{count} Buchungen"
      """)

      assert AddressForms.unmarked(load(path)) == ["de/booking: One booking"]
    end

    test "needs a marker when its translation uses the usual form", %{path: path} do
      edit(path, "de", "booking", "<<Wählen Sie|Wähle>>", "Wählen Sie")

      assert AddressForms.unmarked(load(path)) == ["de/booking: Choose a time"]
    end

    test "needs the comment that it has one form when it has no marker", %{path: path} do
      edit(path, "de", "booking", "# one form\n", "")

      assert AddressForms.unmarked(load(path)) == ["de/booking: Your time zone"]
    end

    test "is found by the usual form although it is said to have one form", %{path: path} do
      write(path, "de", """
      # one form
      msgid "Changed your mind?"
      msgstr "Ihre Meinung geändert?"
      """)

      assert AddressForms.unmarked(load(path)) == ["de/booking: Changed your mind?"]
    end

    test "is left alone when only the host reads it", %{path: path} do
      write(path, "de", """
      # host only
      msgid "Your guests were told"
      msgstr "Ihre Gäste wurden informiert"
      """)

      assert AddressForms.unmarked(load(path)) == []
    end

    test "is not asked for in a host domain or an unlisted language", %{path: path} do
      edit(path, "es", "booking", "<<Tu|Su>>", "Tu")

      assert AddressForms.unmarked(load(path, address_form_locales: ["de"])) == []
    end

    test "is not asked for while untranslated, which completeness reports", %{path: path} do
      edit(path, "de", "booking", "<<Ihre|Deine>> Buchung, %{name}", "")

      assert AddressForms.unmarked(load(path)) == []
    end
  end

  test "a usual-form word left outside the markers of a marked entry fails", %{path: path} do
    edit(path, "de", "booking", "<<Ihre|Deine>> Buchung", "<<Ihre|Deine>> Buchung für Sie")

    assert AddressForms.outside_markers(load(path)) == ["de/booking: Your booking, %{name}"]
    assert AddressForms.unmarked(load(path)) == []
  end

  describe "a usual-form word in a marker's second text" do
    test "fails where the two texts differ", %{path: path} do
      edit(path, "de", "booking", "Warte bitte>>", "Prüfe Ihre E-Mails>>")

      assert AddressForms.in_second_text(load(path)) == ["de/booking: Please wait"]
    end

    test "passes in a marker with the same text on both sides", %{path: path} do
      edit(path, "de", "booking", "<<Ihre|Deine>> Buchung", "<<Ihre|Deine>> Buchung <<Sie|Sie>>")

      assert AddressForms.in_second_text(load(path)) == []
      assert AddressForms.outside_markers(load(path)) == []
    end

    test "is found in a formal second text too", %{path: path} do
      edit(path, "es", "booking", "|Espere>>", "|Espere tu turno>>")

      assert AddressForms.in_second_text(load(path)) == ["es/booking: Please wait"]
    end
  end

  describe "a second-form word in the text the usual form reads" do
    test "fails outside every marker", %{path: path} do
      edit(path, "de", "booking", "<<Ihre|Deine>> Buchung", "<<Ihre|Deine>> Buchung bei dir")

      assert AddressForms.in_first_text(load(path)) == ["de/booking: Your booking, %{name}"]
    end

    test "fails in a marker's first text", %{path: path} do
      edit(path, "de", "booking", "<<Ihre|Deine>> Buchung", "<<Deine|Deine>> Buchung")

      assert AddressForms.in_first_text(load(path)) == ["de/booking: Your booking, %{name}"]
    end

    test "fails in an entry without a marker", %{path: path} do
      write(path, "de", """
      msgid "Booked"
      msgstr "Für dich gebucht"
      """)

      assert AddressForms.in_first_text(load(path)) == ["de/booking: Booked"]
    end
  end

  # Translations that each hold one word of the second form, and ones with words
  # that merely start, end or look like one. Italian has no word to look for.
  for {locale, addressed, unaddressed} <- [
        {"cs", ["Pro tebe", "Tvoje rezervace"], ["Vyberte ti dva hosty", "Tyto časy"]},
        {"de", ["Für dich", "Deine Buchung"], ["Direkt zur Dusche"]},
        {"es", ["Usted asistirá"], ["Su reserva", "Gusto"]},
        {"fr", ["Tu as réservé", "Tes réservations"], ["Votre total", "Tous les tests"]},
        {"it", [], ["La sua prenotazione", "Le date con Lei"]},
        {"nl", ["Voor u", "Uw boeking", "De plek is de uwe"], ["Een uur", "Uitnodiging"]},
        {"pl", ["Państwa rezerwacja"], ["W tym państwie", "Trzy państwa"]},
        {"uk", ["Твоя зустріч", "Для тебе"], ["Творити", "Тижні"]}
      ] do
    test "knows the second form of #{locale} by whole words", %{path: path} do
      addressed = unquote(addressed)
      entries = addressed ++ unquote(unaddressed)

      write(
        path,
        unquote(locale),
        Enum.map_join(entries, "\n", &~s(msgid "#{&1}"\nmsgstr "#{&1}"\n))
      )

      catalogues =
        load(path,
          admin_locales: ["en", unquote(locale)],
          address_form_locales: [unquote(locale)]
        )

      assert Enum.sort(AddressForms.in_first_text(catalogues)) ==
               Enum.sort(Enum.map(addressed, &"#{unquote(locale)}/booking: #{&1}"))
    end
  end

  describe "a plural with a marker in some forms only" do
    test "fails", %{path: path} do
      edit(path, "de", "booking", "<<Sie haben|Du hast>> %{count}", "Es sind %{count}")

      assert AddressForms.partly_marked_plurals(load(path)) == [
               "de/booking: You have one booking"
             ]
    end

    test "passes when a form that reads the same in both says so", %{path: path} do
      edit(
        path,
        "de",
        "booking",
        "<<Sie haben|Du hast>> %{count} Buchungen",
        "<<%{count} Buchungen|%{count} Buchungen>>"
      )

      assert AddressForms.partly_marked_plurals(load(path)) == []
    end
  end

  describe "spacing that differs between the two texts" do
    for {defect, msgstr} <- [
          {"doubled", "<<Bitte warten|Warte>> <<Sie|>> kurz"},
          {"leading", "<<Sie|>> warten"},
          {"trailing", "Warten <<Sie|>>"}
        ] do
      test "fails on a #{defect} space in one of them", %{path: path} do
        write(path, "de", """
        msgid "Wait"
        msgstr "#{unquote(msgstr)}"
        """)

        assert AddressForms.uneven_spacing(load(path)) == ["de/booking: Wait"]
      end
    end

    test "is not reported where both texts are spaced alike", %{path: path} do
      write(path, "de", """
      msgid "Wait"
      msgstr " <<Warten|Warte>>  <<Sie|du>> "
      """)

      assert AddressForms.uneven_spacing(load(path)) == []
    end
  end

  for comment <- ["one form", "host only"] do
    test "an entry both marked and commented `#{comment}` fails", %{path: path} do
      edit(
        path,
        "de",
        "booking",
        ~s(msgid "Please wait"),
        ~s(# #{unquote(comment)}\nmsgid "Please wait")
      )

      assert AddressForms.marked_and_commented(load(path)) == ["de/booking: Please wait"]
    end
  end

  describe "a marker no reader gets a second form from" do
    test "fails in a host domain", %{path: path} do
      edit(path, "de", "dashboard_common", "Ihre Übersicht", "<<Ihre|Deine>> Übersicht")

      assert AddressForms.misplaced(load(path)) == ["de/dashboard_common: Your dashboard"]
    end

    test "fails in a language with no second form", %{path: path} do
      findings = AddressForms.misplaced(load(path, address_form_locales: ["de"]))

      assert "es/booking: Please wait" in findings
      assert Enum.all?(findings, &String.starts_with?(&1, "es/booking: "))
    end

    test "fails when the caller names no guest domains", %{path: path} do
      findings = AddressForms.misplaced(load(path, booking_only_domains: nil))

      assert "de/booking: Please wait" in findings
    end
  end

  describe "the other gates read both texts" do
    test "a placeholder dropped from the second text is reported", %{path: path} do
      edit(path, "de", "booking", "Danke dir, %{name}", "Danke dir")

      assert [finding] = Catalogue.placeholder_mismatches(load(path))
      assert finding =~ "de/booking: Thank you, %{name}"
      assert finding =~ ~s(dropped: ["name"])
    end

    test "an unknown placeholder in the second text of a plural is reported", %{path: path} do
      edit(path, "de", "booking", "Du hast>> %{count}", "Du hast>> %{total}")

      assert [finding] = Catalogue.placeholder_mismatches(load(path))
      assert finding =~ ~s(unknown: ["total"])
    end

    test "a text that is empty in one form is untranslated", %{path: path} do
      edit(path, "de", "booking", "|Warte bitte>>", "|>>")

      assert Catalogue.untranslated(load(path)) == ["de/booking: Please wait"]
    end

    test "an ASCII apostrophe in a French second text is reported", %{path: path} do
      write(path, "fr", """
      msgid "Your booking"
      msgstr "<<Votre réservation|L'heure>>"
      """)

      catalogues = load(path, admin_locales: ["en", "fr"], address_form_locales: ["fr"])

      assert Catalogue.ascii_apostrophes(catalogues) == ["fr/booking: Your booking"]
    end
  end

  # Translations that each hold one word of the usual form, and ones with words
  # that merely start, end or look like one.
  for {locale, addressed, unaddressed} <- [
        {"cs", ["Toto je vaše rezervace"], ["Vyhledat vybraný čas"]},
        {"de", ["Der Termin mit Ihnen"], ["Alle sind da, weil sie Zeit haben"]},
        {"es",
         [
           "Para ti",
           "Voy contigo",
           "El turno es tuyo",
           "La hora es tuya",
           "Los turnos son tuyos",
           "Las horas son tuyas"
         ], ["Té y tumbona"]},
        {"fr",
         [
           "VOTRE réservation",
           "Que souhaitez-vous ?",
           "Votre rendez-vous",
           "La place est vôtre",
           "Les places sont vôtres"
         ], ["Vouloir n'est pas pouvoir", "Annuler le rendez-vous", "Rendez-vous confirmé"]},
        {"it", ["Il tuo orario", "Contando anche te"], ["Titolo e turno", "Un tè caldo"]},
        {"nl", ["Kies je tijd", "Doe het jezelf", "De plek is de jouwe"], ["Jeugd en journaal"]},
        {"pl",
         [
           "Wybrano dla ciebie",
           "Spotkanie z tobą",
           "Wysłaliśmy to tobie",
           "Czeka cię spotkanie"
         ], ["Tylko tydzień, ciasto"]},
        {"uk", ["Ваша зустріч"], ["Вибрати час"]}
      ] do
    test "knows the usual form of #{locale} by whole words", %{path: path} do
      addressed = unquote(addressed)
      entries = addressed ++ unquote(unaddressed)

      write(
        path,
        unquote(locale),
        Enum.map_join(entries, "\n", &~s(msgid "#{&1}"\nmsgstr "#{&1}"\n))
      )

      catalogues =
        load(path,
          admin_locales: ["en", unquote(locale)],
          address_form_locales: [unquote(locale)]
        )

      assert Enum.sort(AddressForms.unmarked(catalogues)) ==
               Enum.sort(Enum.map(addressed, &"#{unquote(locale)}/booking: #{&1}"))
    end
  end

  test "a listed language with no pattern for one of its forms is refused", %{path: path} do
    write(path, "xx", """
    msgid "Addressed"
    msgstr "Xx"
    """)

    catalogues = load(path, admin_locales: ["en", "xx"], address_form_locales: ["xx"])

    assert_raise ArgumentError, ~r/pattern for "xx"'s usual form/, fn ->
      AddressForms.unmarked(catalogues)
    end

    assert_raise ArgumentError, ~r/pattern for "xx"'s second form/, fn ->
      AddressForms.in_first_text(catalogues)
    end
  end

  test "the shared case needs the backend of a caller that names guest domains" do
    # Expanded outside a module: the refusal comes before anything is defined.
    use_without_backend =
      quote do
        use Tymeslot.GettextCompletenessCase,
          gettext_path: "priv/gettext",
          booking_only_domains: ["booking"],
          async: true
      end

    assert_raise ArgumentError, ~r/:backend/, fn -> Code.eval_quoted(use_without_backend) end
  end
end
