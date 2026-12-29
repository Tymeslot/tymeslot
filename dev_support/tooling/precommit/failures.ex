defmodule Tymeslot.Precommit.Failures do
  @moduledoc """
  The closing block of a failed gate: every failure with what it takes to fix
  it, so that nobody has to search the run's log.

  Each failed step's output is reduced to entries. What an entry holds depends
  on the step:

    * **the suite**: the test's location, name and seed, whether it failed again
      when rerun alone, the assertion or exception, the stack trace, the errors
      and warnings it logged, its source up to the line that failed, and the
      application's own code nearest the failure. A partition that died before
      its tally, or that `--warnings-as-errors` failed, is an entry of its own.
    * **credo** and **dialyzer**: the location, the whole message and the lines
      around it.
    * **format**: the files, since `mix format` is the whole fix.
    * **any other step**, or output none of these recognise: the output itself,
      without the compiler's progress lines.

  Entries are detailed until a step has used `@detail_bytes`; the rest are
  listed by location and title. Long lines and long messages lose their middle,
  never their start or end, and the block says how much was left out.

  The block sits between two marker lines at the start of a line, which the
  workspace `mix.sh` matches on to repeat it in its own summary. Everything
  between them is indented, so no output quoted there can pass for a marker or
  for one of the runner's result lines.
  """

  alias Tymeslot.Precommit.SourceExcerpt

  @begin_marker "precommit: failures"
  @end_marker "precommit: end of failures"

  @detail_bytes 12_000
  @max_line 500
  @max_listed 50
  # Above this many failed tests, the command to run them again names none.
  @max_rerun 10
  @max_logged 6
  @max_frames 12
  # The longest test shown whole; a longer one shows its head and the lines up
  # to the one that failed.
  @whole_test 40

  @suite_commands ~w[test test.elixir]
  @dialyzer_commands ~w[dialyzer dialyzer.incremental]

  @type failure ::
          {name :: String.t(), args :: [String.t()], code :: non_neg_integer(),
           output :: String.t()}
  @type entry :: %{location: String.t() | nil, title: String.t(), lines: [String.t()]}

  @doc """
  The block for `failures`, empty when there are none.

  Options: `:roots` is where owned applications' source is (see
  `Tymeslot.Precommit.SourceExcerpt`), and `:notes` the suite's summary lines,
  which carry the verdict on each test rerun alone.
  """
  @spec block([failure()], keyword()) :: String.t()
  def block([], _opts), do: ""

  def block(failures, opts) do
    body =
      failures
      |> Enum.map(&section(&1, opts))
      |> Enum.intersperse([""])
      |> Enum.concat()
      |> Enum.map_join("\n", &indent(&1, 2))

    "\n#{@begin_marker}\n#{body}\n#{@end_marker}\n"
  end

  defp section({name, [command | _rest] = args, code, output}, opts) do
    output = plain(output)

    entries =
      case entries(command, output, opts) do
        [] -> [whole_output(output)]
        entries -> entries
      end

    [shorten("#{name} (#{code}): mix #{Enum.join(args, " ")}")] ++
      again(command, entries) ++ render(entries)
  end

  # What runs or fixes exactly these entries.
  defp again(command, entries) when command in @suite_commands do
    case located(entries) do
      [] -> []
      many when length(many) > @max_rerun -> ["run again: mix #{command} --failed"]
      locations -> ["run again: mix #{command} #{Enum.join(locations, " ")}"]
    end
  end

  defp again("format", entries) do
    case located(entries) do
      [] -> []
      files -> ["fix: mix format #{Enum.join(files, " ")}"]
    end
  end

  defp again(_command, _entries), do: []

  defp located(entries),
    do: for(%{location: location} when location != nil <- entries, do: location)

  # The first entry is always detailed, whatever its size.
  defp render(entries) do
    {rendered, _used} =
      entries
      |> Enum.with_index(1)
      |> Enum.map_reduce(0, fn {entry, index}, used ->
        details = Enum.map(entry.lines, &indent(&1, 3))
        size = details |> Enum.map(&byte_size/1) |> Enum.sum()

        if index == 1 or used + size <= @detail_bytes,
          do: {{:detailed, heading(entry, index), details}, used + size},
          else: {{:listed, heading(entry, index)}, @detail_bytes}
      end)

    {detailed, listed} = Enum.split_with(rendered, &match?({:detailed, _heading, _lines}, &1))

    Enum.flat_map(detailed, fn {:detailed, heading, lines} -> ["", heading | lines] end) ++
      list_rest(listed)
  end

  defp list_rest([]), do: []

  defp list_rest(listed) do
    {shown, left_out} = Enum.split(listed, @max_listed)

    ["", "also failed (details in the log):"] ++
      Enum.map(shown, fn {:listed, heading} -> heading end) ++
      if(left_out == [], do: [], else: ["and #{length(left_out)} more"])
  end

  defp heading(%{location: nil, title: title}, index), do: shorten("#{index}. #{title}")

  defp heading(%{location: location, title: title}, index),
    do: "#{index}. #{location}  #{title}" |> String.trim_trailing() |> shorten()

  defp entries(command, output, opts) when command in @suite_commands,
    do:
      output
      |> String.split(~r/^--- partition \d+ of \d+ ---$/m)
      |> Enum.flat_map(&suite(&1, opts))

  defp entries("credo", output, _opts), do: credo(output)
  defp entries("format", output, _opts), do: unformatted(output)
  defp entries(command, output, _opts) when command in @dialyzer_commands, do: dialyzer(output)
  defp entries("test.js", output, _opts), do: javascript(output)
  defp entries(_command, _output, _opts), do: []

  # The suite

  @test_header ~r/^\s{1,3}\d+\) (.+)$/
  # What follows a failure in the output of a run: the next one, the tally, or
  # the progress dots of the tests after it.
  @test_end ~r/^(\s{1,3}\d+\) |Finished in |[.*?]+$)/
  @frame ~r/^\s+(?:\(([a-z][a-z0-9_]*) [^)]+\) )?(\S+\.exs?):(\d+): /
  @tally ~r/^(Result: |\d+ tests?, |There are no tests to run)/m

  defp suite(section, opts) do
    lines = String.split(section, "\n")
    seed = first_capture(~r/^Running ExUnit with seed: (\d+)/m, section)
    tests = failed_tests(lines, seed, opts)

    tests ++ aborted_by_warnings(section, lines) ++ died(section, tests)
  end

  defp failed_tests(lines, seed, opts) do
    lines
    |> chunk_from(@test_header)
    |> Enum.map(fn [header | rest] ->
      [_line, title] = Regex.run(@test_header, header)
      failed_test(title, Enum.take_while(rest, &(not (&1 =~ @test_end))), seed, opts)
    end)
  end

  defp failed_test(title, body, seed, opts) do
    {location, body} = pop_location(body)
    {body, logged} = split_at(body, ~r/^\s*The following output was logged:/)
    {message, trace} = split_at(body, ~r/^\s*stacktrace:/)
    frames = Enum.take_while(trace, &(&1 =~ ~r/^\s{6,}\S/))

    %{
      location: location,
      title: title,
      lines:
        List.wrap(run_facts(title, seed, opts)) ++
          (message |> dedent() |> clip(40, 15)) ++
          under("stacktrace:", frames |> dedent() |> clip(@max_frames, 3)) ++
          under("logged:", logged_lines(logged)) ++
          test_source(location, frames) ++
          application_source(frames, Keyword.get(opts, :roots, %{}))
    }
  end

  defp pop_location([line | rest] = body) do
    case Regex.run(~r/^\s+(\S+\.exs?:\d+)$/, line) do
      [_line, location] -> {location, rest}
      nil -> {nil, body}
    end
  end

  defp pop_location([]), do: {nil, []}

  defp run_facts(title, seed, opts) do
    facts =
      List.wrap(seed && "seed #{seed}") ++
        List.wrap(verdict(title, Keyword.get(opts, :notes, [])))

    if facts != [], do: Enum.join(facts, "; ")
  end

  # The notes name a rerun test as ExUnit's heading does; see
  # `Tymeslot.Precommit.FailedTests.verdicts/4`.
  defp verdict(title, notes) do
    Enum.find_value(notes, fn note ->
      case String.split(String.trim_leading(note), title <> ": ", parts: 2) do
        ["", verdict] -> "rerun by itself, it #{verdict}"
        _other_test -> nil
      end
    end)
  end

  # Errors first, as the likelier cause. ExUnit indents what the test logged; a
  # line that is not indented is the output of another test.
  defp logged_lines(logged) do
    {errors, warnings} =
      logged
      |> Enum.take_while(&(&1 =~ ~r/^(\s{5}|\s*$)/))
      |> Enum.map(&String.trim/1)
      |> Enum.filter(&(&1 =~ ~r/^\[(error|warning|critical|alert|emergency)\]/))
      |> Enum.uniq()
      |> Enum.split_with(&(not String.starts_with?(&1, "[warning]")))

    clip(errors ++ warnings, @max_logged, 0)
  end

  # From the test's first line to the one that failed, which the last frame in
  # its own file names. A failure outside the file (a linked process, a
  # timeout) leaves only the test's start to go by.
  defp test_source(nil, _frames), do: []

  defp test_source(location, frames) do
    [path, line] = String.split(location, ":")
    start = String.to_integer(line)

    failed =
      frames
      |> Enum.map(&Regex.run(@frame, &1))
      |> Enum.filter(&match?([_line, "", ^path, _number], &1))
      |> Enum.map(fn [_line, _app, _path, number] -> String.to_integer(number) end)
      |> List.last()

    cond do
      failed == nil ->
        SourceExcerpt.lines(path, start..(start + 20), start)

      failed in start..(start + @whole_test) ->
        SourceExcerpt.lines(path, start..(failed + 3), failed)

      # In a helper or a setup above the test, or far down a long one.
      true ->
        SourceExcerpt.lines(path, start..(start + 12), start) ++
          SourceExcerpt.around(path, failed, 12)
    end
  end

  # Where a raised exception came from: the innermost frame in the code of an
  # owned application, or else the test-support helper the test itself called.
  defp application_source(frames, roots) do
    {library, support} =
      frames
      |> Enum.map(&Regex.run(@frame, &1))
      |> Enum.reject(&(&1 == nil or String.ends_with?(Enum.at(&1, 2), "_test.exs")))
      |> Enum.flat_map(fn [_line, app, path, line] ->
        located = SourceExcerpt.locate(if(app != "", do: app), path, roots)
        if located, do: [{path, located, String.to_integer(line)}], else: []
      end)
      |> Enum.split_with(fn {path, _located, _line} -> String.starts_with?(path, "lib/") end)

    case List.first(library) || List.last(support) do
      {_path, located, line} -> SourceExcerpt.around(located, line, 6)
      nil -> []
    end
  end

  # `--warnings-as-errors` fails a suite whose tests all passed. Only the
  # compiler's own warnings count, and those point into a test file.
  defp aborted_by_warnings(section, lines) do
    if section =~ "ERROR! Test suite aborted" do
      warnings =
        lines
        |> chunk_from(~r/^\s*warning: /)
        |> Enum.map(fn block -> Enum.take_while(block, &(String.trim(&1) != "")) end)
        |> Enum.filter(&Enum.any?(&1, fn line -> line =~ ~r/└─ \S+\.exs:\d+/u end))
        |> Enum.uniq()
        |> Enum.map(fn [_title | _rest] = block ->
          %{location: nil, title: "warning in a test file", lines: dedent(block)}
        end)

      if warnings == [], do: [whole_output(section)], else: warnings
    else
      []
    end
  end

  # A run that ended before its tally was killed or never started, and only its
  # last output says why. The text before the first partition is empty.
  defp died(section, []) do
    if String.trim(section) == "" or section =~ @tally or
         section =~ "ERROR! Test suite aborted",
       do: [],
       else: [%{whole_output(section) | title: "the run ended before its tests did"}]
  end

  defp died(section, _tests) do
    if section =~ @tally,
      do: [],
      else: [%{whole_output(section) | title: "the run ended before its tests did"}]
  end

  # The static checks

  defp credo(output) do
    output
    |> String.split("\n")
    |> Enum.map(&String.replace(&1, ~r/^┃ ?/u, ""))
    |> chunk_from(~r/^\[[A-Z]\] /)
    |> Enum.map(fn block -> Enum.take_while(block, &(String.trim(&1) != "")) end)
    |> Enum.reject(fn [title | _rest] -> title =~ "Soft limit:" end)
    |> Enum.uniq()
    |> Enum.map(&credo_issue/1)
  end

  defp credo_issue(block) do
    {places, message} = Enum.split_with(block, &(&1 =~ ~r/^\s+\S+\.\w+:\d+/))

    message =
      message |> Enum.map_join(" ", &String.trim/1) |> String.replace(~r/^(\[\w\]) \S /u, "\\1 ")

    case places do
      [place | _rest] ->
        [location | _scope] = String.split(place)
        %{location: location, title: message, lines: source_at(location, 3)}

      [] ->
        %{location: nil, title: message, lines: []}
    end
  end

  @dialyzer_header ~r/^(\S+\.(?:ex|exs|erl|heex):\d+(?::\d+)?):(\w+)$/

  defp dialyzer(output) do
    output
    |> String.split("\n")
    |> chunk_from(@dialyzer_header)
    |> Enum.map(fn [header | rest] ->
      [_line, location, kind] = Regex.run(@dialyzer_header, header)
      message = Enum.take_while(rest, &(not (&1 =~ ~r/^(_{10,}|done \()/)))

      %{
        location: location,
        title: kind,
        lines: clip(squeeze(message), 12, 30) ++ source_at(location, 5)
      }
    end)
  end

  defp source_at(location, margin) do
    [path, line | _column] = String.split(location, ":")
    SourceExcerpt.around(path, String.to_integer(line), margin)
  end

  defp unformatted(output) do
    for [_line, path] <- Regex.scan(~r/^\s*(\/\S+\.(?:exs?|heex))$/m, output) do
      %{location: Path.relative_to_cwd(path), title: "", lines: []}
    end
  end

  # Vitest repeats every failure, with its own source excerpt, under a banner.
  defp javascript(output) do
    case String.split(output, ~r/^.*Failed (Tests|Suites) \d+.*$/mu, parts: 2) do
      [_before, failures] ->
        [%{location: nil, title: "Vitest", lines: failures |> meaningful() |> clip(100, 20)}]

      [_no_banner] ->
        []
    end
  end

  @progress ~r/^\s*(Compiling \d+ files?|Compiling \S+ \(it's taking|Generated \S+ app|Waiting for lock|==> |[.*]+$)/

  defp whole_output(output),
    do: %{location: nil, title: "output", lines: output |> meaningful() |> clip(30, 70)}

  defp meaningful(output),
    do: output |> String.split("\n") |> Enum.reject(&(&1 =~ @progress)) |> squeeze()

  # Text

  defp plain(output),
    do: output |> String.replace_invalid() |> String.replace(~r/\e\[[0-9;]*[A-Za-z]/, "")

  # The runs of lines that each start at one matching `pattern`; what comes
  # before the first is dropped.
  defp chunk_from(lines, pattern) do
    Enum.chunk_while(
      lines,
      nil,
      fn line, chunk ->
        cond do
          line =~ pattern and chunk == nil -> {:cont, [line]}
          line =~ pattern -> {:cont, Enum.reverse(chunk), [line]}
          chunk == nil -> {:cont, nil}
          true -> {:cont, [line | chunk]}
        end
      end,
      fn
        nil -> {:cont, nil}
        chunk -> {:cont, Enum.reverse(chunk), nil}
      end
    )
  end

  defp split_at(lines, pattern) do
    case Enum.split_while(lines, &(not (&1 =~ pattern))) do
      {before, [_heading | rest]} -> {before, rest}
      {before, []} -> {before, []}
    end
  end

  defp under(_heading, []), do: []
  defp under(heading, lines), do: [heading | Enum.map(lines, &indent(&1, 2))]

  defp dedent(lines) do
    margin =
      lines
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.map(&(String.length(&1) - String.length(String.trim_leading(&1))))
      |> Enum.min(fn -> 0 end)

    lines |> Enum.map(&String.slice(&1, margin..-1//1)) |> squeeze()
  end

  # One blank line at most between others, and none at either end.
  defp squeeze(lines) do
    text =
      lines
      |> Enum.map_join("\n", &String.trim_trailing/1)
      |> String.replace(~r/\n{3,}/, "\n\n")
      |> String.trim("\n")

    if text == "", do: [], else: String.split(text, "\n")
  end

  defp clip(lines, head, tail) do
    lines = Enum.map(lines, &shorten/1)
    left_out = length(lines) - head - tail

    if left_out > 1,
      do:
        Enum.take(lines, head) ++
          ["... #{left_out} lines left out ..."] ++ Enum.take(lines, -tail),
      else: lines
  end

  defp shorten(line) do
    if String.length(line) > @max_line,
      do:
        String.slice(line, 0, @max_line - 100) <>
          " ... #{String.length(line) - @max_line} characters left out ... " <>
          String.slice(line, -100, 100),
      else: line
  end

  defp indent("", _width), do: ""
  defp indent(line, width), do: String.duplicate(" ", width) <> line

  defp first_capture(pattern, text) do
    case Regex.run(pattern, text) do
      [_match, capture] -> capture
      nil -> nil
    end
  end
end
