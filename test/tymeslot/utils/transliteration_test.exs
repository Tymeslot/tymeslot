defmodule Tymeslot.Utils.TransliterationTest do
  use ExUnit.Case, async: true

  @moduletag :utils

  alias Tymeslot.Utils.Transliteration

  doctest Transliteration, import: true

  describe "to_slug/1" do
    test "spells Cyrillic, Ukrainian and Russian, whatever its case" do
      assert Transliteration.to_slug("Щоденна ЗУСТРІЧ: об'єкт №1") ==
               "shchodenna-zustrich-obiekt-1"

      assert Transliteration.to_slug("Съёмка") == "semka"
    end

    test "reads a letter typed as a base letter and a combining mark as the letter" do
      assert Transliteration.to_slug("Ча\u0438\u0306") == "chai"
      assert Transliteration.to_slug("\u0406\u0308жа") == "yizha"
    end

    test "spells a Ukrainian letter by its place in the word" do
      spelt = %{
        "Юридична консультація" => "yurydychna-konsultatsiia",
        "Йога" => "yoha",
        "Європа" => "yevropa",
        "Я і «Їжа»" => "ya-i-yizha",
        "Моя надія" => "moia-nadiia",
        "Згода, розгляд" => "zghoda-rozghliad",
        "З’їзд" => "zizd"
      }

      assert Map.new(spelt, fn {name, _slug} -> {name, Transliteration.to_slug(name)} end) ==
               spelt
    end

    test "is empty when nothing can be spelt" do
      assert Enum.map(["🎉🎉", "日本語", "— !", ""], &Transliteration.to_slug/1) == ["", "", "", ""]
    end
  end

  describe "shorten/2" do
    test "leaves a slug within the limit alone, and never ends on a hyphen" do
      assert Transliteration.shorten("strategy", 8) == "strategy"
      assert Transliteration.shorten("one-two-three", 8) == "one-two"
      assert Transliteration.shorten("strategy", 4) == "stra"
    end
  end
end
