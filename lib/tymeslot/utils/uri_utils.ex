defmodule Tymeslot.Utils.UriUtils do
  @moduledoc """
  Utility functions for URI comparison and decoding, and for the ASCII form of
  an internationalised host.
  """

  # What an encoded name may contain to be taken as a host.
  @ascii_host ~r/\A[a-z0-9._-]+\z/

  @doc """
  Decodes a percent-encoded URI string. Returns the original string unchanged
  if the input contains malformed percent-sequences (e.g. `%GG`).
  """
  @spec safe_decode(String.t()) :: String.t()
  def safe_decode(str) do
    URI.decode(str)
  end

  @doc """
  Compares two URI strings for equality, treating percent-encoded and decoded
  forms as equivalent (per RFC 3986). Returns `false` if either argument is nil.
  """
  @spec uri_safe_match?(String.t() | nil, String.t() | nil) :: boolean()
  def uri_safe_match?(a, b) when is_binary(a) and is_binary(b) do
    a == b || safe_decode(a) == safe_decode(b)
  end

  def uri_safe_match?(_a, _b), do: false

  @doc """
  The punycode (`xn--`) form a browser looks an internationalised `host` up
  by, after the same UTS #46 mapping, or `:error` for a name it refuses.
  """
  @spec punycode(String.t()) :: {:ok, String.t()} | :error
  def punycode(host) do
    # `:idna` exits on a label it refuses, and without STD3 rules lets through
    # ASCII a browser would not accept in a host, such as a full-width `@` it
    # maps to `@`.
    ascii = host |> String.to_charlist() |> :idna.encode([:uts46]) |> List.to_string()
    if ascii =~ @ascii_host, do: {:ok, ascii}, else: :error
  catch
    kind, _reason when kind in [:exit, :error] -> :error
  end
end
