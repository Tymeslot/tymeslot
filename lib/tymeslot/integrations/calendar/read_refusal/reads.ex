defmodule Tymeslot.Integrations.Calendar.ReadRefusal.Reads do
  @moduledoc """
  What a sync learnt about which calendars its provider lets be read, for
  `ReadRefusal.settle/2`. It is kept apart from the sync's result, which names
  one failure at most: a calendar may be refused in a sync that failed over
  another, or that completed.
  """

  @enforce_keys [:refused, :unanswered]
  defstruct [:refused, :unanswered, checks_outstanding?: false]

  @typedoc """
  The calendars, by the path or id a sync asks for them by, that the provider
  refused while it took the credentials (`refused`), and those it said nothing
  about, as the sync did not ask, ended first or was ended by another failure
  there (`unanswered`). Every other calendar was read, or is gone. One whose
  listing failed in a way that is its own (too large, its events unreadable, a
  deletion held back, a booking still being looked for) counts as read: the
  provider let it be read.

  A calendar whose refusal has the sync flag the connection for reconnection
  counts as `unanswered`, as its owner is told of it that way: in a CalDAV
  sync, one bookings are written to.

  `checks_outstanding?` is a CalDAV sync's own: whether a calendar that was
  read left the check of a missing booking to be made again
  (`CalDAV.MissingBookings`), whatever the result says.
  """
  @type t :: %__MODULE__{
          refused: [String.t()],
          unanswered: [String.t()],
          checks_outstanding?: boolean()
        }

  @doc "The reads of a sync that asked for no calendar, or was refused none."
  @spec none() :: t()
  def none, do: %__MODULE__{refused: [], unanswered: []}

  @doc "The reads of a sync that learnt nothing about `calendars`."
  @spec unanswered([String.t()]) :: t()
  def unanswered(calendars), do: %__MODULE__{refused: [], unanswered: calendars}

  @doc "Both together, those of `first` listed first."
  @spec merge(t(), t()) :: t()
  def merge(%__MODULE__{} = first, %__MODULE__{} = second) do
    %__MODULE__{
      refused: first.refused ++ second.refused,
      unanswered: first.unanswered ++ second.unanswered,
      checks_outstanding?: first.checks_outstanding? or second.checks_outstanding?
    }
  end
end
