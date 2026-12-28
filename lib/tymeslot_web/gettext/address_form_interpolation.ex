defmodule TymeslotWeb.Gettext.AddressFormInterpolation do
  @moduledoc """
  Gettext interpolation that lets one msgstr hold two forms of address.

  `<<first|second>>` marks the words that differ: the language's usual form,
  then its other form. A msgstr may hold any number of markers, either side may
  be empty, and a whole sentence may sit inside one:

      msgstr "<<Ihr|Dein>> Termin ist bestätigt."

  Both texts are compiled from the catalogue, each with its own placeholders,
  and `Tymeslot.AddressForm.second?/0` picks one at render time. A msgstr with
  no marker compiles as `Gettext.Interpolation.Default` compiles it. A msgid
  shown because there is no translation is never searched for markers, and
  neither is a value bound to a placeholder.

  The backend depends on this module at compile time, so it must not call into
  the application: `Tymeslot.AddressForm` is named in the generated code only.
  A call from here would recompile every catalogue whenever it changed.
  """

  @behaviour Gettext.Interpolation

  alias Gettext.Interpolation.Default
  alias Tymeslot.AddressForm

  @typedoc "Text common to both forms, or a marker's two texts."
  @type segment :: String.t() | {String.t(), String.t()}

  # A marker closes at the last `>>` of a run of `>`, so that its second text
  # may end in a tag (`</b>>>`).
  @delimiters ~r/<<|>>(?!>)|\|/

  @doc """
  The two texts of `msgstr`: the usual form's, then the other form's. Raises a
  `CompileError` on a malformed marker.
  """
  @spec split!(String.t()) :: {String.t(), String.t()}
  def split!(msgstr) do
    segments = parse!(msgstr)

    {Enum.map_join(segments, &first_text/1), Enum.map_join(segments, &second_text/1)}
  end

  @doc """
  `msgstr` as its segments, in order. Raises a `CompileError` on a `<<` or `>>`
  left over, a marker without exactly one `|`, or a marker inside another.
  """
  @spec parse!(String.t()) :: [segment()]
  def parse!(msgstr) do
    tokens = Regex.split(@delimiters, msgstr, include_captures: true, trim: true)

    case Enum.reduce(tokens, {[], nil}, &step(&1, &2, msgstr)) do
      {segments, nil} -> Enum.reverse(segments)
      {_segments, _open_marker} -> malformed!(msgstr)
    end
  end

  @impl Gettext.Interpolation
  defmacro compile_interpolate(message_type, message, bindings) do
    case split!(message) do
      {same, same} ->
        compile_default(message_type, same, bindings)

      {first, second} ->
        quote generated: true do
          if AddressForm.second?() do
            unquote(compile_default(message_type, second, bindings))
          else
            unquote(compile_default(message_type, first, bindings))
          end
        end
    end
  end

  @impl Gettext.Interpolation
  defdelegate runtime_interpolate(message, bindings), to: Default

  @impl Gettext.Interpolation
  defdelegate message_format, to: Default

  defp compile_default(message_type, text, bindings) do
    quote do
      require Default

      Default.compile_interpolate(
        unquote(message_type),
        unquote(text),
        unquote(bindings)
      )
    end
  end

  # The accumulator is the segments read so far, newest first, and the marker
  # being read: `nil`, `{:first, text}` or `{:second, first, text}`.
  defp step("<<", {segments, nil}, _msgstr), do: {segments, {:first, ""}}
  defp step("|", {segments, {:first, first}}, _msgstr), do: {segments, {:second, first, ""}}

  defp step(">>", {segments, {:second, first, second}}, _msgstr),
    do: {[{first, second} | segments], nil}

  defp step("|", {_segments, {:second, _first, _second}}, msgstr), do: malformed!(msgstr)

  defp step(delimiter, _state, msgstr) when delimiter in ["<<", ">>"], do: malformed!(msgstr)

  defp step(text, {segments, open}, msgstr) do
    # A run of four or more `>` leaves a `>>` in the text before the delimiter.
    if String.contains?(text, ">>"), do: malformed!(msgstr)

    case open do
      nil -> {[text | segments], nil}
      {:first, first} -> {segments, {:first, first <> text}}
      {:second, first, second} -> {segments, {:second, first, second <> text}}
    end
  end

  defp first_text({first, _second}), do: first
  defp first_text(text), do: text

  defp second_text({_first, second}), do: second
  defp second_text(text), do: text

  @spec malformed!(String.t()) :: no_return()
  defp malformed!(msgstr) do
    raise CompileError,
      description:
        "malformed form-of-address marker in msgstr #{inspect(msgstr)}: write <<first|second>>, " <>
          "with exactly one | and no marker inside another"
  end
end
