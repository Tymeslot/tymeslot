defmodule Tymeslot.AdminAlertDelivery.Alert do
  @moduledoc """
  How an admin alert is stored and recognised once it is handed off for
  delivery: its metadata in JSON-safe form, its dedup hash, and the count of
  alert emails already enqueued for a category.

  The alert email job (`Tymeslot.Workers.EmailWorker.AdminAlertScheduler`)
  and the digest entry (`Tymeslot.AdminAlertDelivery.Digest`) both store an
  alert this way, so a repeat is recognised whichever path the first one took.
  """

  alias Tymeslot.Jobs
  alias Tymeslot.Workers.EmailWorker

  @email_action "send_admin_alert"

  @doc "The email worker action that sends one admin alert email."
  @spec email_action() :: String.t()
  def email_action, do: @email_action

  @doc """
  The SHA-256 dedup hash of an alert: its category plus its dedup key. Keys
  both the alert email's uniqueness and the digest entry an info alert
  collapses into.

  Queued and completed jobs carry this value and are matched against for 24
  hours, so any change to it emails every alert again once.
  """
  @spec hash(String.t(), String.t()) :: String.t()
  def hash(category, dedup_key) do
    "#{category}:#{dedup_key}"
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16()
  end

  @doc """
  Converts alert metadata to JSON-safe values with string keys, as stored in
  job args and digest entries. Anything without a JSON form is `inspect`ed.
  """
  @spec serialize_metadata(map()) :: map()
  def serialize_metadata(metadata) when is_map(metadata) do
    Map.new(metadata, fn {k, v} -> {to_string(k), serialize_value(v)} end)
  end

  @doc """
  How many admin alert emails in `category` were enqueued at or after
  `since`, in any state, and when the oldest of them was (`nil` when there
  is none). Digests are not counted.
  """
  @spec emailed_since(String.t(), DateTime.t()) :: {non_neg_integer(), DateTime.t() | nil}
  def emailed_since(category, %DateTime{} = since) do
    Jobs.count_inserted_since(
      EmailWorker,
      %{"action" => @email_action, "category" => category},
      since
    )
  end

  defp serialize_value(v) when is_binary(v), do: v
  defp serialize_value(v) when is_boolean(v), do: v
  defp serialize_value(v) when is_atom(v), do: to_string(v)
  defp serialize_value(v) when is_number(v), do: v
  defp serialize_value(v) when is_list(v), do: Enum.map(v, &serialize_value/1)
  defp serialize_value(v) when is_map(v), do: serialize_metadata(v)
  defp serialize_value(v), do: inspect(v)
end
