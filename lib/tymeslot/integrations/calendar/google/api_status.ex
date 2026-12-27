defmodule Tymeslot.Integrations.Calendar.Google.ApiStatus do
  @moduledoc """
  The statuses Google Calendar answers differently from the shared response
  envelope (`Shared.ApiResponse`): a 403 carrying its classification in
  `error.errors[].reason`, a 400 refusing an event's conference, and a 410
  marking a sync token the caller must discard. `Google.CalendarAPI` hands
  every response through `classify/1`, or `classify_create/1` for the create of
  an event.

  A 403 that is neither throttling nor an authorisation failure, such as a
  write to a calendar the account may only read, is `:refused`, as any other
  4xx refusal is in the shared envelope.
  """

  alias Tymeslot.Integrations.Shared.ApiResponse

  @doc """
  The error a Google response stands for, or `:default` when the shared
  envelope handles it.
  """
  @spec classify(term()) :: {:error, atom(), String.t()} | :default
  def classify({:ok, %Req.Response{status: 403, body: body}}) do
    ApiResponse.with_error_object(body, fn error_msg, decoded ->
      classify_403(error_msg, get_in(decoded, ["error", "errors"]) || [])
    end)
  end

  # Google decides per calendar which conferences an event may carry, and
  # refuses a write asking for one it does not allow with a plain 400 ("Invalid
  # conference type value."), worded only in its message. It is told apart
  # from any other 400 because the event itself can still be written, without
  # the conference; every other 400 is left to the shared envelope.
  def classify({:ok, %Req.Response{status: 400, body: body}}) when is_binary(body) do
    with {:ok, %{"error" => %{} = error}} <- Jason.decode(body),
         message when is_binary(message) <- conference_refusal(error) do
      {:error, :conference_refused, message}
    else
      _other -> :default
    end
  end

  def classify({:ok, %Req.Response{status: 410}}) do
    {:error, :gone, "Resource no longer available"}
  end

  def classify(_response), do: :default

  @doc """
  `classify/1` for the create of an event, whose 409 says that the calendar
  has an event under the id already ("The requested identifier already
  exists."). Any other call's 409 is a refusal like the rest.
  """
  @spec classify_create(term()) :: {:error, atom(), String.t()} | :default
  def classify_create({:ok, %Req.Response{status: 409}}),
    do: {:error, :already_exists, "An event with this id already exists"}

  def classify_create(response), do: classify(response)

  defp conference_refusal(error) do
    details = for %{"message" => message} <- List.wrap(error["errors"]), do: message

    Enum.find([error["message"] | details], fn message ->
      is_binary(message) and String.contains?(String.downcase(message), "conference")
    end)
  end

  defp classify_403(error_msg, reasons) do
    reason_strings =
      reasons
      |> Enum.map(&(&1["reason"] || ""))
      |> Enum.map(&String.downcase/1)

    cond do
      "notacalendaruser" in reason_strings ->
        {:error, :not_a_calendar_user, error_msg}

      rate_limited?(error_msg, reason_strings) ->
        {:error, :rate_limited, with_codes(error_msg, reasons)}

      unauthorized_forbidden?(error_msg, reason_strings) ->
        {:error, :unauthorized, error_msg}

      true ->
        {:error, :refused, error_msg}
    end
  end

  # Google's throttling and quota reasons (`rateLimitExceeded`,
  # `userRateLimitExceeded`, `quotaExceeded`, `dailyLimitExceeded`) and the
  # messages it sends with them ("Calendar usage limits exceeded.", "Daily
  # Limit Exceeded") all clear once the window passes, so they are retried.
  #
  # The answer keeps Google's reason code in its message:
  # `BreakerOutcome.classify_per_account_limits/1` tells a limit on the whole
  # project from a user's own by it.
  @rate_limit_reason_fragments ["ratelimit", "quotaexceeded", "limitexceeded", "usagelimits"]
  @rate_limit_message_fragments ["quota", "rate limit", "usage limits", "limit exceeded"]

  defp rate_limited?(error_msg, reason_strings) do
    msg = String.downcase(error_msg)

    Enum.any?(reason_strings, &String.contains?(&1, @rate_limit_reason_fragments)) or
      String.contains?(msg, @rate_limit_message_fragments)
  end

  defp with_codes(error_msg, reasons) do
    case for(%{"reason" => code} when is_binary(code) <- reasons, do: code) do
      [] -> error_msg
      codes -> "#{error_msg} (#{Enum.join(codes, ", ")})"
    end
  end

  defp unauthorized_forbidden?(error_msg, reason_strings) do
    msg = String.downcase(error_msg)

    String.contains?(msg, "insufficient") or
      String.contains?(msg, "forbidden") or
      Enum.any?(reason_strings, &String.contains?(&1, "insufficientpermissions"))
  end
end
