defmodule Tymeslot.BookingPages.SlugSuggestion do
  @moduledoc """
  The address the new-page dialog suggests for a page name, spelt by
  `Tymeslot.Utils.Transliteration`.

  The suggestion always passes the page address rules
  (`Tymeslot.BookingPages.BookingPageSchema`): it is cut to the longest
  address at a hyphen, padded when too short, moved off a reserved word, and
  falls back to `page` when nothing of the name can be spelt. So the only
  error a host can see for it is a genuine clash with another of their pages
  or meeting types.
  """

  alias Tymeslot.BookingPages.BookingPageSchema
  alias Tymeslot.Utils.Transliteration

  @max_length 30
  @min_length 3
  @fallback "page"

  @doc """
  The address to suggest for `name`, or `""` while the name is blank.

      iex> from_name("Erstgespräch für Gründer")
      "erstgespraech-fuer-gruender"

      iex> from_name("Консультація")
      "konsultatsiia"
  """
  @spec from_name(String.t() | nil) :: String.t()
  def from_name(name) when is_binary(name) do
    if String.trim(name) == "", do: "", else: name |> Transliteration.to_slug() |> fit()
  end

  def from_name(_no_name), do: ""

  defp fit(""), do: @fallback

  defp fit(slug) do
    slug
    |> Transliteration.shorten(@max_length)
    |> pad()
    |> avoid_reserved()
  end

  defp pad(slug) when byte_size(slug) < @min_length, do: slug <> "-" <> @fallback
  defp pad(slug), do: slug

  defp avoid_reserved(slug) do
    if BookingPageSchema.reserved?(slug), do: slug <> "-" <> @fallback, else: slug
  end
end
