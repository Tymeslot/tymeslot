defmodule Tymeslot.Integrations.Calendar.CalDAV.Sync.Reads do
  @moduledoc """
  What a sync learnt about which calendars the server lets be read, returned
  beside its result, which names one failure at most: a calendar may be
  refused in a sync that failed over another.
  """

  @enforce_keys [:refused, :unanswered]
  defstruct [:refused, :unanswered]

  @typedoc """
  The paths of the calendars the server refused while it took the credentials
  (`refused`), and of those it said nothing about, as the sync ended first or
  was ended by another failure there (`unanswered`). Every other path was read,
  or is gone. A calendar whose listing failed in a way that is its own (too
  large, its events unreadable, a deletion held back, a booking still being
  looked for) counts as read: the server let it be read.

  A refused calendar bookings are written to counts as `unanswered`: its owner
  is asked to choose another, which the sync's result says.
  """
  @type t :: %__MODULE__{refused: [String.t()], unanswered: [String.t()]}

  @doc "The reads of a sync that asked for no calendar, or was refused none."
  @spec none() :: t()
  def none, do: %__MODULE__{refused: [], unanswered: []}

  @doc "The reads of a sync that learnt nothing about `paths`."
  @spec unanswered([String.t()]) :: t()
  def unanswered(paths), do: %__MODULE__{refused: [], unanswered: paths}

  @doc "Both together, those of `first` listed first."
  @spec merge(t(), t()) :: t()
  def merge(%__MODULE__{} = first, %__MODULE__{} = second) do
    %__MODULE__{
      refused: first.refused ++ second.refused,
      unanswered: first.unanswered ++ second.unanswered
    }
  end
end
