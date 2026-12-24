defmodule Tymeslot.Notifications.Actor do
  @moduledoc """
  Who cancelled or moved a meeting, as the chat channels tell it, and the
  organiser's email about a move.

    * `:attendee` - through the booking's own links;
    * `:host` - in their dashboard, or on the booking's page while signed in;
    * `:calendar` - the host's calendar, where the event was deleted or moved.

  `nil` is an event nobody in particular caused, or a job queued without an
  actor; the message then says only what happened.

  Someone using the booking's own links while signed out counts as the
  attendee: nothing on that page tells the host apart.
  """

  @type t :: :attendee | :host | :calendar

  @arg "acted_by"
  @actors %{"attendee" => :attendee, "host" => :host, "calendar" => :calendar}

  @doc "Adds the actor to a job's args; without one the args are unchanged."
  @spec put_arg(map(), t() | nil) :: map()
  def put_arg(args, nil), do: args

  def put_arg(args, actor) when actor in [:attendee, :host, :calendar],
    do: Map.put(args, @arg, Atom.to_string(actor))

  @doc "The actor a job's args carry, or nil."
  @spec from_args(map()) :: t() | nil
  def from_args(args), do: Map.get(@actors, args[@arg])

  @doc "The actor behind a cancellation's `:caller`: the host, else the attendee."
  @spec from_caller(:organizer | :attendee | nil) :: :host | :attendee
  def from_caller(:organizer), do: :host
  def from_caller(_attendee), do: :attendee
end
