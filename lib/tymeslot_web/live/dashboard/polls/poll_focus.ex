defmodule TymeslotWeb.Dashboard.Polls.PollFocus do
  @moduledoc """
  Where the keyboard focus goes as `PollsComponent` opens and closes the create
  form, a poll's results and the poll editor, and the ids of the headings and
  buttons it goes to.
  """

  alias Phoenix.LiveView.Socket
  alias TymeslotWeb.Dashboard.Polls.SelectedPoll
  alias TymeslotWeb.Live.Shared.ViewFocus

  @spec new_poll_button_id() :: String.t()
  def new_poll_button_id, do: "new-poll-button"

  @doc "The button on a poll's card: it opens the results, or a draft's form."
  @spec open_button_id(Ecto.UUID.t()) :: String.t()
  def open_button_id(poll_id), do: "poll-open-#{poll_id}"

  @spec form_title_id() :: String.t()
  def form_title_id, do: "poll-form-title"

  @spec results_title_id() :: String.t()
  def results_title_id, do: "poll-results-title"

  @spec editor_title_id() :: String.t()
  def editor_title_id, do: "poll-editor-title"

  @spec edit_button_id() :: String.t()
  def edit_button_id, do: "poll-edit-button"

  @spec form_opened(Socket.t()) :: Socket.t()
  def form_opened(socket), do: ViewFocus.opened(socket, form_title_id())

  @doc "The form closed: `draft` is the one it held, or nil for a new poll."
  @spec form_closed(Socket.t(), map() | nil) :: Socket.t()
  def form_closed(socket, nil), do: ViewFocus.closed(socket, [new_poll_button_id()])
  def form_closed(socket, draft), do: ViewFocus.closed(socket, [open_button_id(draft.id)])

  @doc """
  A poll was opened from its card. One deleted meanwhile opens nothing, and the
  button pressed keeps the focus.
  """
  @spec poll_opened(Socket.t()) :: Socket.t()
  def poll_opened(%{assigns: %{selected_poll: nil}} = socket), do: socket

  def poll_opened(%{assigns: %{selected_poll: poll}} = socket) do
    if SelectedPoll.draft(poll),
      do: form_opened(socket),
      else: ViewFocus.opened(socket, results_title_id())
  end

  @spec poll_closed(Socket.t(), Ecto.UUID.t()) :: Socket.t()
  def poll_closed(socket, poll_id), do: ViewFocus.closed(socket, [open_button_id(poll_id)])

  @spec poll_deleted(Socket.t()) :: Socket.t()
  def poll_deleted(socket), do: ViewFocus.closed(socket, [])

  @spec editor_opened(Socket.t()) :: Socket.t()
  def editor_opened(socket), do: ViewFocus.opened(socket, editor_title_id())

  @doc "A poll that is no longer open has no edit button, so its title stands in."
  @spec editor_closed(Socket.t()) :: Socket.t()
  def editor_closed(socket),
    do: ViewFocus.closed(socket, [edit_button_id(), results_title_id()])
end
