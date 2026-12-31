defmodule Tymeslot.Precommit.SourceExcerpt do
  @moduledoc """
  Lines of source around the places a failed step points at, for
  `Tymeslot.Precommit.Failures`.

  A path is looked up under `roots`, which maps the name of each application
  whose source the workspace owns to its directory. A stack frame names the
  application it belongs to, so a frame in a fetched package finds no root and
  gets no excerpt: the code to change is not there.
  """

  @type roots :: %{optional(String.t()) => Path.t()}

  @doc """
  Numbered lines `first..last` of `path`, the `marked` one with a `>` in front,
  under a heading naming the file. Empty when the file cannot be read or has no
  such lines.
  """
  @spec lines(Path.t(), Range.t(), pos_integer()) :: [String.t()]
  def lines(path, first..last//_step, marked) do
    first = max(first, 1)

    with {:ok, source} <- File.read(path),
         [_line | _rest] = excerpt <-
           source |> String.split("\n") |> Enum.slice((first - 1)..(last - 1)//1) do
      numbered =
        excerpt
        |> Enum.with_index(first)
        |> Enum.map(fn {text, number} ->
          marker = if number == marked, do: ">", else: " "
          String.trim_trailing("#{marker} #{String.pad_leading("#{number}", 4)} | #{text}")
        end)

      ["source: #{path}" | numbered]
    else
      _unreadable -> []
    end
  end

  @doc "The lines around `line`, `margin` on each side."
  @spec around(Path.t(), pos_integer(), non_neg_integer()) :: [String.t()]
  def around(path, line, margin), do: lines(path, (line - margin)..(line + margin)//1, line)

  @doc """
  Where the file a stack frame names is, or `nil` when it belongs to no
  application in `roots`. `app` is `nil` for a frame that names none, as a test
  file's does.
  """
  @spec locate(String.t() | nil, Path.t(), roots()) :: Path.t() | nil
  def locate(nil, path, _roots), do: path

  def locate(app, path, roots) do
    case roots do
      %{^app => "."} -> path
      %{^app => root} -> Path.join(root, path)
      _not_owned -> nil
    end
  end
end
