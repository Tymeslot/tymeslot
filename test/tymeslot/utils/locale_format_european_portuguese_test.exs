defmodule Tymeslot.Utils.LocaleFormatEuropeanPortugueseTest do
  @moduledoc """
  European Portuguese (`pt_PT`) is a locale of its own beside Brazilian
  Portuguese (`pt`): the month and weekday words are the same, but Portugal
  writes the first of a month as a plain "1" where Brazil writes "1º".
  """
  use ExUnit.Case, async: true
  @moduletag :utils

  alias Tymeslot.Utils.LocaleFormat

  describe "names" do
    test "has its own month and weekday names, the words Brazil uses" do
      assert Enum.at(LocaleFormat.get_month_names("pt_PT", :full), 2) == "março"
      assert Enum.at(LocaleFormat.get_month_names("pt_PT", :short), 8) == "set"
      assert Enum.at(LocaleFormat.get_weekday_names("pt_PT", :full), 1) == "segunda-feira"
      assert Enum.at(LocaleFormat.get_weekday_names("pt_PT", :short), 6) == "sáb"
      assert LocaleFormat.get_month_names("pt_PT") == LocaleFormat.get_month_names("pt")
      assert LocaleFormat.get_weekday_names("pt_PT") == LocaleFormat.get_weekday_names("pt")
    end

    test "format_month_name/3 names the month in Portuguese, not the English default" do
      assert LocaleFormat.format_month_name(10, "pt_PT", :full) == "outubro"
    end
  end

  describe "the first of a month" do
    test "format_day_of_month/2 is a plain number, which has no ordinal in Portugal" do
      assert LocaleFormat.format_day_of_month(1, "pt_PT") == "1"
    end

    test "format_date/2 writes it as a plain number" do
      assert LocaleFormat.format_date(~D[2026-10-01], "pt_PT") == "1 de outubro de 2026"
    end

    test "format_date_range/3 writes it as a plain number at either end" do
      assert LocaleFormat.format_date_range(~D[2026-10-01], ~D[2026-10-03], "pt_PT") ==
               "1–3 de outubro de 2026"

      assert LocaleFormat.format_date_range(~D[2026-09-30], ~D[2026-10-01], "pt_PT") ==
               "30 de setembro – 1 de outubro de 2026"
    end
  end
end
