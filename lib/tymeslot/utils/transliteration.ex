defmodule Tymeslot.Utils.Transliteration do
  @moduledoc """
  Spells a name as an address, the way it would be typed: Latin letters,
  digits and hyphens.

  Letters of the app's languages are spelt out the way their speakers type
  them in an address: German umlauts as `ae`/`oe`/`ue`, `ß` as `ss`, Polish
  `ł` as `l`, Cyrillic by the Ukrainian national transliteration (with the
  few Russian letters it lacks), and every other accent dropped
  (Café → cafe). Anything left over that is not a letter or a digit becomes
  a hyphen.
  """

  @spelt_out %{
    "ä" => "ae",
    "ö" => "oe",
    "ü" => "ue",
    "ß" => "ss",
    "ł" => "l",
    "đ" => "d",
    "ø" => "o",
    "æ" => "ae",
    "œ" => "oe",
    # Ukrainian (KMU 2010), then the Russian letters it lacks.
    "а" => "a",
    "б" => "b",
    "в" => "v",
    "г" => "h",
    "ґ" => "g",
    "д" => "d",
    "е" => "e",
    "є" => "ie",
    "ж" => "zh",
    "з" => "z",
    "и" => "y",
    "і" => "i",
    "ї" => "i",
    "й" => "i",
    "к" => "k",
    "л" => "l",
    "м" => "m",
    "н" => "n",
    "о" => "o",
    "п" => "p",
    "р" => "r",
    "с" => "s",
    "т" => "t",
    "у" => "u",
    "ф" => "f",
    "х" => "kh",
    "ц" => "ts",
    "ч" => "ch",
    "ш" => "sh",
    "щ" => "shch",
    "ь" => "",
    "ю" => "iu",
    "я" => "ia",
    "ё" => "e",
    "ы" => "y",
    "э" => "e",
    "ъ" => "",
    "'" => "",
    "’" => "",
    "ʼ" => ""
  }

  @spelt_out_keys Map.keys(@spelt_out)

  @doc """
  `name` spelt as an address, however long, or `""` when nothing of it can
  be spelt (emoji, punctuation, a script the table lacks).

      iex> to_slug("Ознайомча розмова")
      "oznaiomcha-rozmova"

      iex> to_slug("日本語")
      ""
  """
  @spec to_slug(String.t()) :: String.t()
  def to_slug(name) when is_binary(name) do
    name
    |> String.normalize(:nfc)
    |> String.downcase()
    |> String.replace(@spelt_out_keys, &Map.fetch!(@spelt_out, &1))
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  @doc """
  `slug` cut to `max_length` at the last hyphen that keeps it within, so no
  word is left half spelt; a single word longer than that is cut where it
  must.

      iex> shorten("strategy-session", 12)
      "strategy"
  """
  @spec shorten(String.t(), pos_integer()) :: String.t()
  def shorten(slug, max_length) when byte_size(slug) <= max_length, do: slug

  def shorten(slug, max_length) do
    cut = binary_part(slug, 0, max_length)

    case :binary.matches(cut, "-") do
      [] -> cut
      matches -> cut |> binary_part(0, matches |> List.last() |> elem(0)) |> String.trim("-")
    end
  end
end
