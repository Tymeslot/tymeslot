defmodule Tymeslot.Infrastructure.Logging.ProviderBody do
  @moduledoc """
  What a log line carries of a provider's error reply.

  A reply is free text that can name a mailbox, a tenant or a server, and may
  repeat a credential. `excerpt/1` is for lines written in production: short,
  with GUIDs and email addresses masked as well. `redact/1` keeps more, for
  debug lines, and masks credentials only.

  A JSON reply is redacted key by key and encoded again, because `Redactor`
  works on text and cannot tell a key from a value: in
  `"reason": "ACCESS_TOKEN_SCOPE_INSUFFICIENT", "domain": "googleapis.com"` it
  takes the reason for the name of a secret and swallows what follows it.
  """

  alias Tymeslot.Infrastructure.Logging.EmailMasker
  alias Tymeslot.Infrastructure.Logging.MetadataRedactor
  alias Tymeslot.Infrastructure.Logging.Redactor

  @redact_max_bytes 2_048
  @excerpt_max_bytes 200

  # Stands for what lies below the depth `MetadataRedactor` walks to.
  @too_deep "[NESTED TOO DEEPLY]"

  # With or without dashes; the bare form also covers a hex dump. Unanchored,
  # since either can run straight into the text around it.
  @guid ~r/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}|(?:0x)?[0-9a-f]{32,}/i

  @doc """
  `body` with its credentials redacted, cut to #{@redact_max_bytes} bytes.
  """
  @spec redact(term()) :: String.t()
  def redact(body) do
    case decode_container(body) do
      {:ok, decoded} ->
        decoded
        |> MetadataRedactor.redact()
        |> redact_strings(MetadataRedactor.max_depth())
        |> Jason.encode!()
        |> Redactor.truncate(@redact_max_bytes)

      :error ->
        Redactor.redact_and_truncate(body, @redact_max_bytes)
    end
  end

  @doc """
  The first #{@excerpt_max_bytes} bytes of `body`, or of a message taken from
  it, with credentials, GUIDs and email addresses masked.
  """
  @spec excerpt(term()) :: String.t()
  def excerpt(body) do
    # Masked before the cut to the excerpt, which could otherwise leave part of
    # an identifier too short to recognise.
    body
    |> redact()
    |> String.replace(@guid, "[GUID]")
    |> EmailMasker.mask_emails()
    |> Redactor.truncate(@excerpt_max_bytes)
  end

  defp decode_container(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) -> {:ok, decoded}
      _scalar_or_text -> :error
    end
  end

  defp decode_container(_body), do: :error

  # Besides the keys `Redactor` alone knows, a message inside the reply can
  # repeat a credential under a harmless key.
  defp redact_strings(text, _depth) when is_binary(text), do: Redactor.redact(text)

  defp redact_strings(term, depth) when depth <= 0 and (is_map(term) or is_list(term)),
    do: @too_deep

  defp redact_strings(term, depth) when is_map(term),
    do: Map.new(term, fn {key, value} -> {key, redact_entry(key, value, depth - 1)} end)

  defp redact_strings(term, depth) when is_list(term),
    do: Enum.map(term, &redact_strings(&1, depth - 1))

  defp redact_strings(term, _depth), do: term

  defp redact_entry(key, value, depth) do
    if Redactor.secret_name?(key), do: "[REDACTED]", else: redact_strings(value, depth)
  end
end
