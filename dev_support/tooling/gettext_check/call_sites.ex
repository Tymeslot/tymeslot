defmodule Tymeslot.GettextCheck.CallSites do
  @moduledoc """
  Digests the parts of one source file that decide what `mix gettext.extract`
  takes from it, so that an edit anywhere else in the file leaves the digest
  where it was.

  Extraction records each gettext macro expansion's backend, domain, context,
  message, plural and extracted comment, against the file it sits in. With
  `write_reference_line_numbers: false` that file is the whole reference, so a
  message's position within it does not reach the catalogue. What can reach it
  is therefore:

    * **each call whose name contains "gettext"**, with the arguments
      extraction reads. For the gettext macros (`dgettext/3`, `dngettext/5`
      and the rest, their `_with_backend` forms, local or through
      `Gettext.Macros`) those are the backend, domain, context, message and
      plural; the count and the bindings are read only at runtime, so a change
      to them leaves the digest alone, though a gettext call nested inside
      them counts as a call of its own. A `_noop` macro, `gettext_comment/1`
      and any other call naming gettext count with every argument;
    * **each `use`, `import`, `require` or `alias` naming gettext**, which
      decides the backend, and so the catalogue, a call lands in;
    * **the definitions of module attributes those calls read**, directly or
      through another attribute's definition, since the macros expand an
      argument such as `@domain` at compile time.

  Calls are kept in the order they appear, directives among them, so a call
  moving from one module's backend to another's in the same file moves the
  digest. Line and column metadata is dropped, so reformatting, or editing
  code above a call, does not.

  `.ex` and `.exs` files are read through their AST, which keeps calls apart
  from documentation, comments and strings that merely mention gettext. A
  `~H` template inside one, and a `.heex` or `.eex` file, is Elixir only
  inside its expressions, so there each occurrence of the word has to begin a
  parenthesised call, which is cut out and parsed on its own; in HEEx, an `@`
  in a call is an assign rather than a module attribute.

  ## When the whole file is digested instead

  The narrowing rests on extraction reading nothing beyond the parts above, so
  wherever that cannot be shown the file's whole contents are digested:

    * a file that does not parse, or a template occurrence of the word that
      does not begin a call that parses;
    * a file defining a macro, since its body can emit a gettext call, or
      fill in a caller's arguments, in a form none of the rules above sees;
    * a call whose expanded arguments contain `unquote`, as in a `for` that
      defines one clause per entry of a module attribute: the message is then
      built from a loop variable the call never names;
    * a call piped into, whose first argument sits outside the call.

  One construct is still out of reach: a macro defined in one file whose
  expansion supplies the message or domain to a call in another, as in
  `dgettext("d", msg())` with `msg/0` a macro. Nothing in either repository
  does this, and extraction itself is the wrong place to hide a message. If
  one is ever added, have `Tymeslot.GettextCheck.Fingerprint` digest whole
  files.
  """

  @word ~r/gettext/i
  @identifier ~r/[\w.]*gettext[\w.]*/i
  @directives [:use, :import, :require, :alias]
  @macro_definitions [:defmacro, :defmacrop]

  # How many leading arguments each gettext macro expands at compile time; the
  # count and the bindings after them are runtime values.
  @compile_time_arity %{
    "gettext" => 1,
    "pgettext" => 2,
    "dgettext" => 2,
    "dpgettext" => 3,
    "ngettext" => 2,
    "pngettext" => 3,
    "dngettext" => 3,
    "dpngettext" => 4
  }

  @doc """
  Returns the SHA-256 digest of the extraction-relevant parts of `contents`,
  read as the file at `path` (whose extension decides how it is parsed).
  """
  @spec digest(Path.t(), binary()) :: binary()
  def digest(path, contents) do
    term =
      case sites(Path.extname(path), contents) do
        {:ok, sites} -> {:sites, sites}
        :whole -> {:whole, contents}
      end

    :crypto.hash(:sha256, :erlang.term_to_binary(term))
  end

  defp sites(extension, contents) when extension in [".ex", ".exs"], do: elixir_sites(contents)
  defp sites(_template, contents), do: template_sites(contents)

  defp elixir_sites(contents) do
    with {:ok, ast} <- Code.string_to_quoted(contents, emit_warnings: false),
         false <- defines_macro?(ast),
         {:ok, sites} <- collect(ast) do
      {:ok, sites ++ attribute_definitions(ast, sites)}
    else
      _unparsed_or_macro -> :whole
    end
  end

  defp defines_macro?(ast), do: contains_form?(ast, @macro_definitions)

  defp contains_form?(ast, forms) do
    ast
    |> Macro.prewalk(false, fn
      {form, _meta, args} = node, found when is_atom(form) and is_list(args) ->
        {node, found or form in forms}

      node, found ->
        {node, found}
    end)
    |> elem(1)
  end

  defp collect(ast) do
    {_ast, acc} = Macro.prewalk(ast, {:ok, []}, &collect_node/2)

    case acc do
      {:ok, sites} -> {:ok, Enum.reverse(sites)}
      :whole -> :whole
    end
  end

  defp collect_node(node, :whole), do: {node, :whole}

  defp collect_node(
         {:sigil_H, _meta, [{:<<>>, _parts_meta, [template]}, _modifiers]} = node,
         {:ok, sites}
       )
       when is_binary(template) do
    case template_sites(template) do
      {:ok, found} -> {node, {:ok, Enum.reverse(found, sites)}}
      :whole -> {node, :whole}
    end
  end

  defp collect_node({:|>, _meta, [_piped, call]} = node, acc) do
    if site?(call), do: {node, :whole}, else: {node, acc}
  end

  defp collect_node(node, {:ok, sites} = acc) do
    with true <- site?(node),
         site = site(node),
         false <- contains_form?(site, [:unquote, :unquote_splicing]) do
      {node, {:ok, [site | sites]}}
    else
      false -> {node, acc}
      true -> {node, :whole}
    end
  end

  defp site({name, meta, args}) when is_atom(name),
    do: strip({name, meta, compile_time_args(name, args)})

  defp site(
         {{:., _dot_meta, [{:__aliases__, _alias_meta, [:Gettext, :Macros]}, name]} = callee,
          meta, args}
       ),
       do: strip({callee, meta, compile_time_args(name, args)})

  defp site(node), do: strip(node)

  defp compile_time_args(name, args) do
    name = Atom.to_string(name)
    base = String.replace_suffix(name, "_with_backend", "")
    backend = if base == name, do: 0, else: 1

    case Map.fetch(@compile_time_arity, base) do
      {:ok, arity} -> Enum.take(args, arity + backend)
      :error -> args
    end
  end

  defp site?({{:., _dot_meta, [_receiver, name]}, _meta, args})
       when is_atom(name) and is_list(args),
       do: names_gettext?(name)

  defp site?({name, _meta, args} = node) when name in @directives and is_list(args),
    do: Macro.to_string(node) =~ @word

  defp site?({name, _meta, args}) when is_atom(name) and is_list(args), do: names_gettext?(name)
  defp site?(_node), do: false

  defp names_gettext?(name), do: Atom.to_string(name) =~ @word

  defp attribute_definitions(ast, sites) do
    definitions =
      ast
      |> Macro.prewalk([], fn
        {:@, _at_meta, [{name, _meta, [_value]}]} = node, acc when is_atom(name) ->
          {node, [{name, strip(node)} | acc]}

        node, acc ->
          {node, acc}
      end)
      |> elem(1)
      |> Enum.reverse()

    read = sites |> Enum.flat_map(&attributes_read/1) |> MapSet.new() |> read_through(definitions)

    for {name, definition} <- definitions, MapSet.member?(read, name), do: definition
  end

  # Widens `read` with the attributes its definitions read in turn, until no
  # definition adds one.
  defp read_through(read, definitions) do
    widened =
      for {name, definition} <- definitions,
          MapSet.member?(read, name),
          attribute <- attributes_read(definition),
          into: read,
          do: attribute

    if MapSet.equal?(widened, read), do: read, else: read_through(widened, definitions)
  end

  defp attributes_read(site) do
    site
    |> Macro.prewalk([], fn
      {:@, _at_meta, [{name, _meta, context}]} = node, acc
      when is_atom(name) and is_atom(context) ->
        {node, [name | acc]}

      node, acc ->
        {node, acc}
    end)
    |> elem(1)
  end

  # Every quoted 3-tuple is a node with metadata in the middle, since a literal
  # 3-tuple quotes as `{:{}, meta, elements}`.
  defp strip(ast) do
    Macro.prewalk(ast, fn
      {form, _meta, args} -> {form, [], args}
      other -> other
    end)
  end

  defp template_sites(text) do
    scanned =
      @identifier
      |> Regex.scan(text, return: :index)
      |> Enum.reduce_while({0, []}, fn [{start, length}], {from, sites} ->
        # An occurrence inside a call already taken was read with that call.
        if start < from,
          do: {:cont, {from, sites}},
          else: take_call(text, start, start + length, sites)
      end)

    case scanned do
      :whole -> :whole
      {_from, sites} -> {:ok, Enum.reverse(sites)}
    end
  end

  # The call is read as Elixir source is, so a gettext call nested in its
  # bindings counts too.
  defp take_call(text, start, name_end, sites) do
    with false <- piped_into?(text, start),
         {ast, stop} <- call_at(text, start, name_end),
         {:ok, found} <- collect(ast) do
      {:cont, {stop, Enum.reverse(found, sites)}}
    else
      _no_call -> {:halt, :whole}
    end
  end

  defp piped_into?(text, start),
    do: text |> binary_part(0, start) |> String.trim_trailing() |> String.ends_with?("|>")

  # The call beginning at `start` whose name ends at `name_end`, parsed, with
  # the offset just past its closing parenthesis; nil when the name is not
  # followed by a parenthesised call that parses.
  defp call_at(text, start, name_end) do
    rest = binary_part(text, name_end, byte_size(text) - name_end)
    open = byte_size(rest) - byte_size(String.trim_leading(rest))

    with <<"(", after_open::binary>> <- binary_part(rest, open, byte_size(rest) - open),
         {:ok, inner} <- closing(after_open, 1, false, 0),
         stop = name_end + open + 1 + inner,
         {:ok, ast} <-
           Code.string_to_quoted(binary_part(text, start, stop - start), emit_warnings: false) do
      {ast, stop}
    else
      _no_call -> nil
    end
  end

  # Bytes up to and including the parenthesis closing the one already opened.
  # Parentheses inside a string literal do not count; every byte it tests for
  # is ASCII, which never occurs inside a multi-byte UTF-8 sequence.
  defp closing(<<>>, _depth, _in_string, _count), do: :error

  defp closing(<<?\\, _escaped, rest::binary>>, depth, true, count),
    do: closing(rest, depth, true, count + 2)

  defp closing(<<?", rest::binary>>, depth, in_string, count),
    do: closing(rest, depth, not in_string, count + 1)

  defp closing(<<_byte, rest::binary>>, depth, true, count),
    do: closing(rest, depth, true, count + 1)

  defp closing(<<?(, rest::binary>>, depth, false, count),
    do: closing(rest, depth + 1, false, count + 1)

  defp closing(<<?), _rest::binary>>, 1, false, count), do: {:ok, count + 1}

  defp closing(<<?), rest::binary>>, depth, false, count),
    do: closing(rest, depth - 1, false, count + 1)

  defp closing(<<_byte, rest::binary>>, depth, false, count),
    do: closing(rest, depth, false, count + 1)
end
