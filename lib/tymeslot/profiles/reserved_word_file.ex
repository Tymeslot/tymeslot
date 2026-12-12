defmodule Tymeslot.Profiles.ReservedWordFile do
  @moduledoc """
  Reads the word lists under `priv/reserved_usernames/`, at compile time,
  for `Tymeslot.Profiles.ReservedPaths` and `Tymeslot.Profiles.BrandNames`.

  A list file holds one entry per line. Blank lines and lines starting with
  `#` are skipped, and only the first tab-separated field of a line is the
  entry, so a generated file can carry where each entry came from. A line
  such as `[exact]` opens a section (`sections!/1`).
  """

  @doc "Every entry in the file at `path`, in file order."
  @spec words!(Path.t()) :: [String.t()]
  def words!(path), do: path |> entries!() |> Enum.reject(&section?/1)

  @doc """
  The file's entries grouped under the section line above them, as a map
  from section name to entries. Entries above the first section line are
  an error: they would belong to no section.
  """
  @spec sections!(Path.t()) :: %{String.t() => [String.t()]}
  def sections!(path) do
    {sections, _current} =
      path
      |> entries!()
      |> Enum.reduce({%{}, nil}, fn entry, {sections, current} ->
        cond do
          section?(entry) ->
            name = String.slice(entry, 1..-2//1)
            {Map.put_new(sections, name, []), name}

          is_nil(current) ->
            raise ArgumentError, "#{path}: #{inspect(entry)} sits above every section"

          true ->
            {Map.update!(sections, current, &[entry | &1]), current}
        end
      end)

    Map.new(sections, fn {name, entries} -> {name, Enum.reverse(entries)} end)
  end

  defp entries!(path) do
    path
    |> File.read!()
    |> String.split("\n")
    |> Enum.map(&(&1 |> String.split("\t") |> hd() |> String.trim()))
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
  end

  defp section?(entry), do: String.starts_with?(entry, "[") and String.ends_with?(entry, "]")
end
