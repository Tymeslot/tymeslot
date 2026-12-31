defmodule TymeslotWeb.Dashboard.Automation.FormFocus do
  @moduledoc """
  Where the keyboard focus goes as the webhook, Telegram and Slack forms open
  and close, and the ids of the headings and buttons it goes to.
  """

  alias Phoenix.LiveView.Socket
  alias TymeslotWeb.Live.Shared.ViewFocus

  @type channel :: :webhook | :telegram | :slack

  @spec title_id(channel()) :: String.t()
  def title_id(channel), do: "#{channel}-form-title"

  @doc "The button that opens an empty form."
  @spec add_button_id(channel()) :: String.t()
  def add_button_id(channel), do: "#{channel}-add"

  @doc """
  The button on a card that opens its form: Edit or, while the integration is
  still being set up, the one that carries on with that.
  """
  @spec edit_button_id(channel(), integer()) :: String.t()
  def edit_button_id(channel, id), do: "#{channel}-edit-#{id}"

  @spec opened(Socket.t(), channel()) :: Socket.t()
  def opened(socket, channel), do: ViewFocus.opened(socket, title_id(channel))

  @doc """
  The form closed: `integration` is the one it held, or nil for a new one. An
  integration given up before it was saved has no card, so the focus goes to
  the button that adds one.
  """
  @spec closed(Socket.t(), channel(), %{:id => integer(), optional(atom()) => term()} | nil) ::
          Socket.t()
  def closed(socket, channel, nil), do: ViewFocus.closed(socket, [add_button_id(channel)])

  def closed(socket, channel, %{id: id}),
    do: ViewFocus.closed(socket, [edit_button_id(channel, id), add_button_id(channel)])
end
