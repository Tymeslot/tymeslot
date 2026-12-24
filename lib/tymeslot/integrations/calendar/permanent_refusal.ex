defmodule Tymeslot.Integrations.Calendar.PermanentRefusal do
  @moduledoc """
  Which failed writes of a booking a calendar has declined for good, so that
  sending the same write again would be declined the same way.

  Google and Outlook name theirs `:refused` themselves
  (`Tymeslot.Integrations.Shared.ApiResponse`). The other two families answer
  in a vocabulary their syncs, their connection tests and the dashboard
  calendar read too, so only a booking's write is judged here, by the provider
  it went to, and keeps the reason beside the verdict: `{:refused, reason}`.

    * The CalDAV family: a 403, a 405 and any other 4xx without a reason of its
      own, except 423 (locked) and 425 (too early), which pass. The write is
      still queued for replay, so a permission given back recovers it.
    * Exchange: only a permission the server denied in so many words, in an
      answer it gave after accepting the login. No HTTP status counts, since a
      server that has lost its sign-in backend refuses a valid login with one,
      and Exchange has no queue to recover the write from.
  """

  alias Tymeslot.Integrations.Calendar.ProviderConfig

  @passing_statuses [423, 425]
  @denied_codes ~w(ErrorAccessDenied ErrorCreateItemAccessDenied)

  @type refusal :: {:refused, term()}

  @doc """
  `result` with a reason that is a permanent refusal by `provider` marked as
  `{:refused, reason}`; any other result as it is.
  """
  @spec mark(result, atom()) :: result | {:error, refusal()} | {:error, refusal(), term()}
        when result: term()
  def mark({:error, reason}, provider), do: {:error, verdict(reason, provider)}
  def mark({:error, reason, message}, provider), do: {:error, verdict(reason, provider), message}
  def mark(result, _provider), do: result

  defp verdict(reason, provider) do
    if permanent?(ProviderConfig.family_of(provider), reason),
      do: {:refused, reason},
      else: reason
  end

  defp permanent?(:caldav, reason) when reason in [:forbidden, :method_not_allowed], do: true

  defp permanent?(:caldav, {:unexpected_status, status}) when status in 400..499,
    do: status not in @passing_statuses

  defp permanent?(:ews, {:response_code, code}), do: code in @denied_codes
  defp permanent?(_family, _reason), do: false
end
