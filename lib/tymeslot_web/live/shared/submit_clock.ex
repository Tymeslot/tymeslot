defmodule TymeslotWeb.Live.Shared.SubmitClock do
  @moduledoc """
  Times a LiveView's public form for `Tymeslot.Security.SubmitTiming`: `start/1`
  where the form appears, `check/2` (or `shown_at/1`, for a check the domain
  runs) in its submit handler. The reading stays in the socket's assigns and
  never reaches the browser. Whether a mount is a rejoin does come from the
  browser (below), so a client speaking the LiveView protocol can claim one
  and go untimed: the check stops scripts that submit at once, nothing more.

  A LiveView that rejoins after a dropped connection mounts afresh, and so
  does any form it shows: a visitor who sends the form they filled in before
  the drop would be timed from the reconnect and could be refused for it. A
  rejoined LiveView is therefore never timed. The `on_mount/4` hook notes the
  rejoin from LiveView's `_mounts` connect param, which counts the joins
  before this one, and `start/1` then takes no reading.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, get_connect_params: 1]

  alias Tymeslot.Security.SubmitTiming
  alias TymeslotWeb.Helpers.ClientIP

  @reading :submit_clock_shown_at
  @rejoined :submit_clock_rejoined

  @type socket :: Phoenix.LiveView.Socket.t()

  @doc "Notes whether this mount is a rejoin, which `start/1` leaves untimed."
  @spec on_mount(:default, map() | :not_mounted_at_router, map(), socket()) :: {:cont, socket()}
  def on_mount(:default, _params, _session, socket) do
    rejoined = connected?(socket) and rejoin?(get_connect_params(socket))
    {:cont, assign(socket, @rejoined, rejoined)}
  end

  defp rejoin?(%{"_mounts" => mounts}) when is_integer(mounts), do: mounts > 0
  defp rejoin?(_connect_params), do: false

  @doc "Whether the LiveView rejoined after a dropped connection, as `on_mount/4` noted."
  @spec rejoined?(socket()) :: boolean()
  def rejoined?(socket), do: socket.assigns[@rejoined] == true

  @doc """
  Starts the clock: the form has just appeared. Takes no reading on the static
  render, whose process ends with the response, nor in a rejoined LiveView.

  Showing the form again keeps the first reading. A form shown again usually
  comes back filled in (after a slot lost to a clash, Back on a paged journey,
  another day picked), and a visitor who only has to press the button again
  would otherwise be refused for pressing it quickly.
  """
  @spec start(socket()) :: socket()
  def start(socket) do
    if connected?(socket) and not rejoined?(socket) and is_nil(shown_at(socket)),
      do: assign(socket, @reading, SubmitTiming.start()),
      else: socket
  end

  @doc "The reading `start/1` took, or `nil` for a form left untimed."
  @spec shown_at(socket()) :: integer() | nil
  def shown_at(socket), do: socket.assigns[@reading]

  @doc "Checks the submit against the reading (`Tymeslot.Security.SubmitTiming.check/3`)."
  @spec check(socket(), SubmitTiming.form()) :: :ok | {:error, :too_fast}
  def check(socket, form) do
    SubmitTiming.check(form, shown_at(socket), %{
      ip_address: ClientIP.get(socket),
      user_agent: ClientIP.get_user_agent(socket)
    })
  end
end
