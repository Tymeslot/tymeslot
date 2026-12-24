defmodule Tymeslot.Infrastructure.Logging.LogFormat do
  @moduledoc """
  Renders arbitrary terms as Logger metadata values.

  An error reason logged as `reason: inspect(reason)` is a string by the
  time it reaches `MetadataRedactor`, so the filter can no longer see the
  keys inside it: an `{:error, %{"access_token" => _}}` from a provider goes
  out whole. `reason/1` redacts the term before it becomes a string, with the
  filter's own key rules, and scrubs the string afterwards for what only
  shows up in text (bearer headers, query-string tokens, email addresses).

      Logger.error("Token refresh failed", reason: LogFormat.reason(reason))

  The output is bounded, so a reason that carries a whole HTTP response body
  cannot turn one log line into megabytes.

  `text/1` and `banner/3` give text that is already rendered the same
  masking, and `job_error/2` the reason a failed job stores.

  Every call is a runtime call: nothing here is a macro, so using the module
  adds no compile-time dependency to its callers.
  """

  alias Tymeslot.Infrastructure.Logging.EmailMasker
  alias Tymeslot.Infrastructure.Logging.MetadataRedactor
  alias Tymeslot.Infrastructure.Logging.Redactor

  # Per collection and per string respectively; the byte cap below bounds
  # the whole, since a nested term multiplies the per-collection limit.
  @inspect_opts [limit: 50, printable_limit: 1_024]
  @max_bytes 4_096

  @doc """
  Inspects `term` for a log line, with sensitive values redacted and the
  output bounded to #{@max_bytes} bytes.
  """
  @spec reason(term()) :: String.t()
  def reason(term) do
    term
    |> MetadataRedactor.redact()
    |> inspect(@inspect_opts)
    |> text()
  end

  @doc """
  Masks email addresses and credentials in `text` and bounds it, without the
  quotes `reason/1` puts around a string.
  """
  @spec text(String.t()) :: String.t()
  def text(text) when is_binary(text) do
    text
    |> EmailMasker.mask_emails()
    |> Redactor.redact_and_truncate(@max_bytes)
  end

  @doc """
  `Exception.format_banner/3` for a log line, masked and bounded by `text/1`:
  an exception's message can quote whatever the failing call was given.
  """
  @spec banner(Exception.kind(), term(), Exception.stacktrace()) :: String.t()
  def banner(kind, payload, stacktrace \\ []),
    do: kind |> Exception.format_banner(payload, stacktrace) |> text()

  @doc """
  What a worker returns as `{:error, _}` for `reason`. Oban stores it with the
  job, so a mail server's refusal that quotes the recipient must not go in as
  it is.

  An atom carries no data and is returned unchanged, for callers that match on
  it. Any other reason becomes `summary`, a colon and the masked reason. Error
  tracking groups exhausted jobs by the text before the first `": "`
  (`Tymeslot.Infrastructure.ErrorTracking.ObanOutcomes`), so the summary is a
  fixed text and the detail after it does not split the group.
  """
  @spec job_error(String.t(), term()) :: atom() | String.t()
  def job_error(_summary, reason) when is_atom(reason), do: reason
  def job_error(summary, reason) when is_binary(reason), do: "#{summary}: #{text(reason)}"
  def job_error(summary, reason), do: "#{summary}: #{reason(reason)}"

  @doc """
  Formats `stacktrace` for a log line with every frame's arguments reduced to
  their count.

  A frame can carry the call's arguments in place of its arity (the top
  frame of a `FunctionClauseError` does), and `Exception.format_stacktrace/1`
  and `Exception.format/3` print them inspected: a crash while applying a
  calendar event puts the whole event, attendees' addresses included, into
  the log line. The arity says which clause was called without that.
  """
  @spec stacktrace(Exception.stacktrace()) :: String.t()
  def stacktrace(stacktrace) when is_list(stacktrace) do
    stacktrace
    |> Enum.map(&without_arguments/1)
    |> Exception.format_stacktrace()
  end

  defp without_arguments({module, function, args, location}) when is_list(args),
    do: {module, function, length(args), location}

  defp without_arguments({function, args, location}) when is_list(args),
    do: {function, length(args), location}

  defp without_arguments(frame), do: frame
end
