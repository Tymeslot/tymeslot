defmodule Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines do
  @moduledoc """
  Reading and writing a stored iCalendar document as a list of logical
  content lines (RFC 5545 §3.1), for the modules that edit such a document in
  place rather than serialising a new one (`ICalBuilder.Patcher`,
  `ICalBuilder.Series`).

  Lines are unfolded on the way in and folded again on the way out, so an
  edit works on whole properties and every line it leaves alone goes back to
  the server with its content unchanged. Only the lines a component begins and
  ends with come back in upper case, whatever case they were written in
  (RFC 5545 §2), so that those editing the document find them.
  """

  alias Tymeslot.Integrations.Calendar.ICalBuilder.LineFolder

  @doc """
  Splits `document` into unfolded content lines, dropping blank ones.
  """
  @spec split(String.t()) :: [String.t()]
  def split(document) when is_binary(document) do
    document
    |> LineFolder.unfold_lines()
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&if(property_name(&1) in ["BEGIN", "END"], do: String.upcase(&1), else: &1))
  end

  @doc "Whether `document` holds a `VEVENT`."
  @spec event?(String.t()) :: boolean()
  def event?(document) when is_binary(document), do: "BEGIN:VEVENT" in split(document)

  @doc """
  Joins content lines back into a document: CRLF-terminated and folded to 75
  octets per RFC 5545 §3.1.
  """
  @spec join([String.t()]) :: String.t()
  def join(lines) when is_list(lines) do
    lines
    |> Enum.join("\r\n")
    |> Kernel.<>("\r\n")
    |> LineFolder.fold_lines()
  end

  @doc """
  Splits `lines` at the first `terminator`, returning the lines before it and
  the lines after it; the terminator itself is dropped. Without a terminator,
  every line is taken.
  """
  @spec take_until([String.t()], String.t(), [String.t()]) :: {[String.t()], [String.t()]}
  def take_until(lines, terminator, acc \\ [])
  def take_until([], _terminator, acc), do: {Enum.reverse(acc), []}
  def take_until([terminator | rest], terminator, acc), do: {Enum.reverse(acc), rest}
  def take_until([line | rest], terminator, acc), do: take_until(rest, terminator, [line | acc])

  @doc """
  The upcased property name of a content line. It runs to the first parameter
  separator or the value separator, whichever comes first (RFC 5545 §3.1).
  """
  @spec property_name(String.t()) :: String.t()
  def property_name(line) do
    line
    |> String.split([";", ":"], parts: 2)
    |> hd()
    |> String.upcase()
  end

  # The properties whose value is made of dates, and so never holds a colon.
  @date_properties ~w(DTSTART DTEND EXDATE RDATE RECURRENCE-ID)

  @doc """
  Splits a content line into its name with parameters and its value:
  `"DTSTART;TZID=Europe/Berlin:20260504T100000"` gives
  `{"DTSTART;TZID=Europe/Berlin", "20260504T100000"}`. A line without a value
  separator gives `{line, ""}`.

  A parameter value may be quoted, and a quoted one may hold a colon
  (`ALTREP="http://..."`), so the separator is the first colon outside quotes,
  or simply the first one in a line that leaves a quote open. The value of a
  date property holds no colon, so there it is the last one, which also reads
  a zone name that holds a colon and lacks its quotes.
  """
  @spec split_value(String.t()) :: {String.t(), String.t()}
  def split_value(line) do
    separator =
      if property_name(line) in @date_properties,
        do: last_colon(line, byte_size(line) - 1),
        else: first_colon(line)

    case separator do
      nil ->
        {line, ""}

      at ->
        <<name_and_params::binary-size(^at), ?:, value::binary>> = line
        {name_and_params, value}
    end
  end

  defp last_colon(_line, -1), do: nil

  defp last_colon(line, at),
    do: if(:binary.at(line, at) == ?:, do: at, else: last_colon(line, at - 1))

  defp first_colon(line) do
    with :open_quote <- outside_quotes(line, ?:, 0, false),
         {at, _length} <- :binary.match(line, ":") do
      at
    else
      :nomatch -> nil
      at_or_none -> at_or_none
    end
  end

  # The offset of the first `char` outside quotes, `nil` when there is none,
  # and `:open_quote` when there is none before a quote that is never closed.
  defp outside_quotes(<<>>, _char, _at, true), do: :open_quote
  defp outside_quotes(<<>>, _char, _at, false), do: nil
  defp outside_quotes(<<char, _rest::binary>>, char, at, false), do: at

  defp outside_quotes(<<?", rest::binary>>, char, at, quoted?),
    do: outside_quotes(rest, char, at + 1, not quoted?)

  defp outside_quotes(<<_other, rest::binary>>, char, at, quoted?),
    do: outside_quotes(rest, char, at + 1, quoted?)

  @doc """
  The parameters of `name_and_params`, the first half of `split_value/1`, as
  written (`["TZID=Europe/Berlin", "VALUE=DATE-TIME"]`). A quoted value may
  hold the semicolon that separates them; an open quote quotes nothing.
  """
  @spec parameters(String.t()) :: [String.t()]
  def parameters(name_and_params) do
    case split_parameters(name_and_params, []) do
      :open_quote -> name_and_params |> String.split(";") |> tl()
      [_name | parameters] -> parameters
    end
  end

  defp split_parameters(rest, acc) do
    case outside_quotes(rest, ?;, 0, false) do
      :open_quote ->
        :open_quote

      nil ->
        Enum.reverse([rest | acc])

      at ->
        <<parameter::binary-size(^at), ?;, rest::binary>> = rest
        split_parameters(rest, [parameter | acc])
    end
  end

  @doc """
  The value of the parameter `name` (upcased) of `name_and_params` without its
  quotes, or `nil` when it has none.
  """
  @spec parameter(String.t(), String.t()) :: String.t() | nil
  def parameter(name_and_params, name) do
    name_and_params
    |> parameters()
    |> Enum.find_value(fn parameter ->
      with [key, value] when byte_size(key) == byte_size(name) <-
             String.split(parameter, "=", parts: 2),
           ^name <- String.upcase(key) do
        value |> String.trim() |> String.trim("\"")
      else
        _another -> nil
      end
    end)
  end

  @doc """
  The zone name in the `TZID` parameter of `name_and_params`, or `nil`. A
  parameter value has no escapes, but some clients repeat the ones of the
  `TZID` property that defines the zone, so they are read here as they are
  there and the two names match either way.
  """
  @spec tzid(String.t()) :: String.t() | nil
  def tzid(name_and_params) do
    case parameter(name_and_params, "TZID") do
      nil -> nil
      name -> unescape(name)
    end
  end

  @doc """
  A `TEXT` value with its escapes read (RFC 5545 §3.3.11), in one pass: each
  is read once, so the escaped backslash in `\\\\new` stays a backslash before
  "new" rather than becoming a line break, and an uppercase `\\N` is a line
  break too.
  """
  @spec unescape(String.t()) :: String.t()
  def unescape(text), do: unescape(text, "")

  defp unescape(<<"\\", char, rest::binary>>, acc) when char in [?n, ?N],
    do: unescape(rest, acc <> "\n")

  defp unescape(<<"\\", char, rest::binary>>, acc) when char in [?\\, ?;, ?,],
    do: unescape(rest, <<acc::binary, char>>)

  defp unescape(<<char, rest::binary>>, acc), do: unescape(rest, <<acc::binary, char>>)
  defp unescape(<<>>, acc), do: acc

  @doc """
  The first line in `lines` whose property is `name` (upcased), or `nil`.
  """
  @spec find(String.t(), [String.t()]) :: String.t() | nil
  def find(name, lines) do
    Enum.find(lines, &(property_name(&1) == name))
  end
end
