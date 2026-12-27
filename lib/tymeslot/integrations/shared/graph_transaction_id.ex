defmodule Tymeslot.Integrations.Shared.GraphTransactionId do
  @moduledoc """
  The `transactionId` an event create sends Microsoft Graph, so that a POST
  retried after its answer was lost (a timeout after Graph wrote the event) is
  answered with that event instead of writing a second one.

  Two cases stay open. An event whose answer was lost, for a meeting then moved,
  is left at its old time: the create at the new time carries another id, and
  nothing links the first. And Microsoft does not say what a replay answers once
  the event has been deleted, so it may name an event the organiser removed
  meanwhile.
  """

  alias Ecto.UUID

  @doc """
  The id standing for `create`: whatever tells one create from another. The
  same term always gives the same id.

  A retry must be named by the same term, and a create that must not be
  answered with an earlier event by a different one. That covers an event at
  another time, since a replay answers with the event at its old time, and one
  written in place of an event since deleted.
  """
  @spec derive(term()) :: UUID.t()
  def derive(create) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(create, [:deterministic]))
    # The digest's first 128 bits as a version 5 UUID, the form Graph's own
    # examples give the id in.
    <<a::48, _version::4, b::12, _variant::2, c::62, _rest::binary>> = digest
    UUID.load!(<<a::48, 5::4, b::12, 2::2, c::62>>)
  end
end
