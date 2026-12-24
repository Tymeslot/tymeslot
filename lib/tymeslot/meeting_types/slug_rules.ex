defmodule Tymeslot.MeetingTypes.SlugRules do
  @moduledoc """
  The rules a meeting type's address follows: the slug a name gives, the
  slug that identifies a type (its custom one, else its name's), the random
  slug a type gets when its name gives none, the addresses no type may have
  and the longest slug allowed.

  The schema validates against these, and `Tymeslot.MeetingTypes.Slugs`,
  which looks types up by slug, resolves through them, so the address a
  type is saved under and the one it is found by follow one rule.

  A name's non-ASCII letters become separators ("Café" gives `caf`), and a
  name is transliterated only when that leaves nothing of it ("Консультація"
  gives `konsultatsiia`). Transliterating every name would change the address
  of types whose links are already shared.

  A name nothing can be spelt from (emoji, a script without a
  transliteration) gives `""`, which is no address: whatever saves such a
  type without a custom slug gives it one of `slug_for_unspellable/1`.
  """

  alias Tymeslot.Utils.Transliteration

  # Reserved because the URL layer rewrites "<n>min" into "<n>-minutes" for
  # legacy duration links, which would break round-tripping of such a slug.
  @reserved_format ~r/^\d+min$/

  # Reserved because a fixed route would shadow the type's address:
  # `/:username/poll/:token` (the public poll voting page) shadows
  # `/:username/poll/book`, `/:username/series/:series_uid` (a booking
  # series' page) `/:username/series/book`, and `/:username/thank-you` (and
  # a page's `/:username/:page/thank-you`) the type's own page. "book" is
  # free: a name-derived slug can be "book" anyway, and
  # `TymeslotWeb.Live.Scheduling.PageAddress` reads a page's
  # `/:username/:page/book` as its type slugged "book".
  @reserved ~w(poll series thank-you)

  @max_length 80

  @doc """
  The slug a name gives: lowercased, each run of characters other than ASCII
  letters and digits a hyphen. When that leaves nothing, the name's
  transliteration, cut to `max_length/0`; `""` when there is none either.
  """
  @spec from_name(String.t()) :: String.t()
  def from_name(name) when is_binary(name) do
    case ascii_slug(name) do
      "" -> name |> Transliteration.to_slug() |> Transliteration.shorten(@max_length)
      slug -> slug
    end
  end

  defp ascii_slug(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  @doc """
  The custom slug a type called `name` needs to have an address at all: a
  random one when the name gives none, `nil` when the name's own will do.
  """
  @spec slug_for_unspellable(String.t()) :: String.t() | nil
  def slug_for_unspellable(name), do: if(from_name(name) == "", do: random())

  @doc "A random, unguessable slug."
  @spec random() :: String.t()
  def random, do: 8 |> :crypto.strong_rand_bytes() |> Base.encode32(case: :lower, padding: false)

  @doc """
  The slug that identifies a meeting type in its URL: the custom slug when one
  has been set, otherwise the slug its name gives.
  """
  @spec effective(%{:name => String.t(), optional(atom()) => term()}) :: String.t()
  def effective(%{slug: slug}) when is_binary(slug) and slug != "", do: slug
  def effective(%{name: name}), do: from_name(name)

  @doc "Whether `slug` is an address no meeting type may have."
  @spec reserved?(String.t()) :: boolean()
  def reserved?(slug), do: Regex.match?(@reserved_format, slug) or slug in @reserved

  @doc "The longest custom slug a meeting type may have."
  @spec max_length() :: pos_integer()
  def max_length, do: @max_length
end
