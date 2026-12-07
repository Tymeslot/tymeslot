defmodule TymeslotWeb.Live.Scheduling.SlotReads do
  @moduledoc """
  The per-visitor limit on reading what a booking page offers
  (`:booking_slot_read`).

  Each read runs queries and the slot engine, and past the cached booking
  window or while a calendar is failing it also asks the host's provider, so
  an anonymous visitor may not start them without end. The three reads (the
  month's days, a week view's week, a day's times) call `charge/2` where they
  start, so no way into the page goes round the limit.

  One charge covers one read of each kind: changing the timezone reads the
  month, the week and the day again and costs a single charge. A kind read
  again takes a new charge, so a burst of the same click is charged click by
  click.

  Not charged: the organiser's verified preview of their own page, and what
  the page refreshes by itself when the host's calendar or a session's seats
  change (`uncharged/2`), which the visitor did not ask for.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.Helpers.ClientIP
  alias TymeslotWeb.Live.Scheduling.PreviewMode

  @type kind :: :month | :week | :day

  @doc """
  Charges a read of `kind` to the visitor's address, unless their last charge
  still covers it. `{:error, socket}` past the limit: the caller reads nothing.
  """
  @spec charge(Socket.t(), kind()) :: {:ok, Socket.t()} | {:error, Socket.t()}
  def charge(socket, kind) do
    covered = socket.assigns[:slot_reads_covered] || []

    cond do
      covered == :uncharged or PreviewMode.owner_preview?(socket) ->
        {:ok, socket}

      kind in covered ->
        {:ok, assign(socket, :slot_reads_covered, List.delete(covered, kind))}

      RateLimiter.check(:booking_slot_read, ClientIP.get(socket)) == :ok ->
        {:ok, assign(socket, :slot_reads_covered, List.delete([:month, :week, :day], kind))}

      true ->
        {:error, assign(socket, :slot_reads_covered, [])}
    end
  end

  @doc "Runs `refresh`, a refresh the visitor did not ask for, without charging its reads."
  @spec uncharged(Socket.t(), (Socket.t() -> Socket.t())) :: Socket.t()
  def uncharged(socket, refresh) do
    covered = socket.assigns[:slot_reads_covered]

    socket
    |> assign(:slot_reads_covered, :uncharged)
    |> refresh.()
    |> assign(:slot_reads_covered, covered)
  end
end
