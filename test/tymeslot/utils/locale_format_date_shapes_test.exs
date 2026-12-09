defmodule Tymeslot.Utils.LocaleFormatDateShapesTest do
  use ExUnit.Case, async: true
  @moduletag :utils

  alias Tymeslot.Utils.LocaleFormat

  describe "weekday and short date shapes" do
    # 2026-02-05 is a Thursday.
    @date ~D[2026-02-05]

    for {locale, weekday_date, short, short_weekday} <- [
          {"en", "Thursday, 5 February 2026", "5 Feb", "Thu 5 Feb"},
          {"de", "Donnerstag, 5. Februar 2026", "5. Feb", "Do 5. Feb"},
          {"fr", "jeudi 5 février 2026", "5 févr.", "jeu. 5 févr."},
          {"it", "giovedì 5 febbraio 2026", "5 feb", "gio 5 feb"},
          {"cs", "čtvrtek 5. února 2026", "5. úno", "čt 5. úno"},
          {"uk", "Четвер, 5 лютого 2026", "5 лют", "Чт 5 лют"},
          {"pl", "czwartek, 5 lutego 2026", "5 lut", "czw. 5 lut"},
          {"pt_PT", "quinta-feira, 5 de fevereiro de 2026", "5 de fev", "qui 5 de fev"},
          {"es", "jueves, 5 de febrero de 2026", "5 de feb", "jue 5 de feb"},
          {"nl", "donderdag 5 februari 2026", "5 feb.", "do 5 feb."}
        ] do
      test "#{locale}: orders the date parts the way the language writes them" do
        locale = unquote(locale)

        assert LocaleFormat.format_weekday_date(@date, locale) == unquote(weekday_date)
        assert LocaleFormat.format_short_date(@date, locale) == unquote(short)
        assert LocaleFormat.format_short_weekday_date(@date, locale) == unquote(short_weekday)
      end
    end

    test "pt: links day, month and year with \"de\"" do
      assert LocaleFormat.format_weekday_date(@date, "pt") ==
               "quinta-feira, 5 de fevereiro de 2026"

      assert LocaleFormat.format_short_date(@date, "pt") == "5 de fev"
      assert LocaleFormat.format_short_weekday_date(@date, "pt") == "qui 5 de fev"
    end

    test "nl: runs the weekday into the date with no comma" do
      # 2026-04-06 is a Monday.
      assert LocaleFormat.format_weekday_date(~D[2026-04-06], "nl") == "maandag 6 april 2026"
      assert LocaleFormat.format_weekday_day_month(~D[2026-04-06], "nl") == "maandag 6 april"
      assert LocaleFormat.format_short_weekday_date(~D[2026-04-06], "nl") == "ma 6 apr."
    end

    test "an unknown locale falls back to English order" do
      assert LocaleFormat.format_weekday_date(@date, "xx") == "Thursday, 5 February 2026"
    end
  end

  describe "format_short_date_with_year/2" do
    for {locale, expected} <- [
          {"en", "5 Feb 2026"},
          {"de", "5. Feb 2026"},
          {"fr", "5 févr. 2026"},
          {"cs", "5. úno 2026"},
          {"pl", "5 lut 2026"},
          {"pt", "5 de fev de 2026"},
          {"pt_PT", "5 de fev de 2026"},
          {"es", "5 de feb de 2026"},
          {"nl", "5 feb. 2026"}
        ] do
      test "#{locale}: adds the year in the locale's order" do
        assert LocaleFormat.format_short_date_with_year(~D[2026-02-05], unquote(locale)) ==
                 unquote(expected)
      end
    end
  end

  describe "format_weekday_datetime/2" do
    # 2026-02-05 is a Thursday.
    @datetime ~U[2026-02-05 14:30:00Z]

    for {locale, expected} <- [
          {"en", "Thursday, 5 February 2026 · 02:30 PM"},
          {"de", "Donnerstag, 5. Februar 2026 · 14:30"},
          {"fr", "jeudi 5 février 2026 · 14:30"},
          {"cs", "čtvrtek 5. února 2026 · 14:30"},
          {"pt", "quinta-feira, 5 de fevereiro de 2026 · 14:30"},
          {"pt_PT", "quinta-feira, 5 de fevereiro de 2026 · 14:30"},
          {"es", "jueves, 5 de febrero de 2026 · 14:30"},
          {"nl", "donderdag 5 februari 2026 · 14:30"}
        ] do
      test "#{locale}: sets the weekday-led date beside the locale's clock" do
        assert LocaleFormat.format_weekday_datetime(@datetime, unquote(locale)) ==
                 unquote(expected)
      end
    end
  end

  describe "Dutch" do
    test "writes the month lowercase, with no linking word and no comma after the weekday" do
      assert LocaleFormat.format_date(~D[2026-04-05], "nl") == "5 april 2026"
      assert LocaleFormat.format_date(~D[2026-05-15], "nl") == "15 mei 2026"
      assert LocaleFormat.format_month_year(4, 2026, "nl") == "April 2026"
    end

    test "writes ranges day first, with no linking word or period" do
      assert LocaleFormat.format_date_range(~D[2026-04-10], ~D[2026-04-12], "nl") ==
               "10–12 april 2026"

      assert LocaleFormat.format_date_range(~D[2026-04-30], ~D[2026-05-02], "nl") ==
               "30 april – 2 mei 2026"
    end

    test "keeps the first of a month a plain number" do
      assert LocaleFormat.format_date(~D[2026-10-01], "nl") == "1 oktober 2026"
      assert LocaleFormat.format_short_date(~D[2026-10-01], "nl") == "1 okt."
    end

    test "abbreviates months with a full stop, except mei" do
      assert LocaleFormat.get_month_names("nl", :short) ==
               ~w(jan. feb. mrt. apr. mei jun. jul. aug. sep. okt. nov. dec.)
    end

    test "names the weekdays Sunday first, in three widths" do
      assert LocaleFormat.get_weekday_names("nl", :full) ==
               ~w(zondag maandag dinsdag woensdag donderdag vrijdag zaterdag)

      assert LocaleFormat.get_weekday_names("nl", :short) == ~w(zo ma di wo do vr za)
      assert LocaleFormat.get_weekday_names("nl", :narrow) == ~w(Z M D W D V Z)
    end

    test "reads the clock as 24-hour" do
      assert LocaleFormat.format_time(~T[14:30:00], "nl") == "14:30"
    end
  end
end
