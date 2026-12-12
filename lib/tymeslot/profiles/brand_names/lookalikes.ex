defmodule Tymeslot.Profiles.BrandNames.Lookalikes do
  @moduledoc """
  Folds the spellings that pass for one another in a link onto one
  skeleton, so `paypa1`, `pay-pal` and `PayPal` all compare as `paypal`.

  The skeleton keeps lowercase letters and digits only, reads `0` as `o`,
  `3` as `e`, `5` as `s` and `rn` as `m`. A `1` stands in for either `l` or
  `i`, so a username has two skeletons (`skeletons/1`) while a listed brand
  is folded once, with `1` as `l`; `i` and `l` themselves are not folded
  together, which would make `mail-cloud` read as `icloud`.
  """

  @digits %{"0" => "o", "3" => "e", "5" => "s"}

  @doc "The skeleton of `text`, reading `1` as `one`: `l` or `i`."
  @spec skeleton(String.t(), String.t()) :: String.t()
  def skeleton(text, one \\ "l") do
    text
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]/, "")
    |> String.replace(["0", "1", "3", "5"], &Map.get(@digits, &1, one))
    |> String.replace("rn", "m")
  end

  @doc "Every skeleton `text` can be read as: one for each reading of `1`."
  @spec skeletons(String.t()) :: [String.t()]
  def skeletons(text), do: Enum.uniq([skeleton(text, "l"), skeleton(text, "i")])
end
