defmodule TymeslotWeb.Components.Dashboard.Integrations.Calendar.DelegatedMailboxesSection do
  @moduledoc """
  The "Other people's mailboxes" section of the Manage calendars modal for an
  Exchange integration: the mailboxes the login lists beside its own, each
  with a control to remove it, and a field to add one.

  Each change is saved at once through
  `Calendar.update_exchange_delegated_mailboxes/3`, which finds the calendars
  of the new list before it stores anything. That reaches the server for
  every mailbox listed, so it runs off the LiveView process. A mailbox the
  server refuses is reported in this section and the list stays as it was;
  a change that is saved reloads `CalendarSettingsComponent`, so the modal
  lists the calendars the new list found.

  An error is shown where the change was asked for: a refused addition on the
  field it was typed in, a refused removal under the list. The controls are
  disabled while a change is saved, which drops keyboard focus from the one
  used, so focus is put back once the answer is in: on the field after a
  saved change, since a removal takes the focused button out of the dialog
  with its row, and on the control used after a refused one.
  """
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar
  alias TymeslotWeb.Components.CoreComponents.Forms
  alias TymeslotWeb.Dashboard.CalendarSettingsComponent
  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Live.Shared.Flash

  require Logger

  @parent_component_id "calendar-settings"

  @impl Phoenix.LiveComponent
  def mount(socket),
    do: {:ok, assign(socket, draft: "", error: nil, error_for: nil, saving: false, used: nil)}

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    {:ok, assign(socket, :mailboxes, socket.assigns.integration.delegated_mailboxes || [])}
  end

  @impl Phoenix.LiveComponent
  def handle_event("add_mailbox", %{"address" => address}, socket) do
    case String.trim(address) do
      "" ->
        {:noreply, socket}

      address ->
        socket
        |> assign(:draft, address)
        |> save(:add, mailboxes(socket) ++ [address], address_id(socket.assigns.id))
    end
  end

  def handle_event("remove_mailbox", %{"address" => address}, socket) do
    mailboxes = mailboxes(socket)
    used = remove_id(socket.assigns.id, Enum.find_index(mailboxes, &(&1 == address)))
    save(socket, :remove, List.delete(mailboxes, address), used)
  end

  # One change at a time: a second, sent while the first is still being
  # discovered, would be built on the list the first is about to replace.
  defp save(%{assigns: %{saving: true}} = socket, _origin, _addresses, _used),
    do: {:noreply, socket}

  defp save(socket, origin, addresses, used) do
    user_id = socket.assigns.current_user.id
    integration_id = socket.assigns.integration.id

    {:noreply,
     socket
     |> assign(saving: true, error: nil, error_for: origin, used: used)
     |> start_async(
       :save,
       Tasks.with_context(fn ->
         Calendar.update_exchange_delegated_mailboxes(user_id, integration_id, addresses)
       end)
     )}
  end

  @impl Phoenix.LiveComponent
  def handle_async(:save, {:ok, {:ok, integration}}, socket) do
    Flash.info(dgettext("dashboard_calendar_providers", "Mailboxes updated"))
    send(self(), {:integration_updated, :calendar})

    send_update(CalendarSettingsComponent,
      id: @parent_component_id,
      managing_calendar_id: integration.id
    )

    {:noreply,
     socket
     |> assign(saving: false, draft: "")
     |> push_event("focus", %{id: address_id(socket.assigns.id)})}
  end

  def handle_async(:save, {:ok, {:error, reason}}, socket),
    do: {:noreply, refused(socket, reason)}

  def handle_async(:save, {:exit, reason}, socket) do
    Logger.error("Updating Exchange mailboxes crashed", reason: LogFormat.reason(reason))
    {:noreply, refused(socket, :crashed)}
  end

  # The list is unchanged, so the control used is still there to return to.
  defp refused(socket, reason) do
    socket
    |> assign(saving: false, error: error_message(reason))
    |> push_event("focus", %{id: socket.assigns.used || address_id(socket.assigns.id)})
  end

  defp mailboxes(socket), do: socket.assigns.mailboxes

  defp address_id(id), do: "#{id}-address"

  defp remove_id(_id, nil), do: nil
  defp remove_id(id, index), do: "#{id}-remove-#{index}"

  # The discovery's own refusal is already a sentence naming the mailbox.
  defp error_message(message) when is_binary(message), do: message
  defp error_message({:rate_limited, message}), do: message

  defp error_message(%Ecto.Changeset{} = changeset),
    do:
      FormErrors.first(changeset, %{
        delegated_mailboxes: dgettext("dashboard_calendar_providers", "Other people's mailboxes")
      })

  defp error_message({:meeting_types_book_into_removed_mailbox, names}),
    do:
      dngettext(
        "dashboard_calendar_providers",
        "%{names} books into this mailbox's calendar. Choose another calendar for it first.",
        "%{names} book into this mailbox's calendar. Choose another calendar for them first.",
        length(names),
        names: Enum.join(names, ", ")
      )

  defp error_message(:not_found),
    do:
      dgettext("dashboard_calendar_settings", "This calendar integration is no longer available.")

  defp error_message(_reason),
    do:
      dgettext(
        "dashboard_calendar_providers",
        "The mailboxes could not be updated. Please try again."
      )

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="mb-6">
      <p id={"#{@id}-title"} class="label">
        {dgettext("dashboard_calendar_providers", "Other people's mailboxes")}
      </p>
      <p class="mb-2 text-token-sm text-tymeslot-500">
        {dgettext(
          "dashboard_calendar_providers",
          "The main calendar of each mailbox is listed below with its owner's address. Its owner must have shared that calendar with you in Outlook."
        )}
      </p>

      <ul :if={@mailboxes != []} aria-labelledby={"#{@id}-title"} class="mb-3 flex flex-col gap-2">
        <li
          :for={{address, index} <- Enum.with_index(@mailboxes)}
          data-address={address}
          class="flex items-center justify-between gap-2 rounded-token-xl border border-tymeslot-100 bg-white px-3.5 py-2"
        >
          <span class="truncate text-token-sm font-bold text-tymeslot-800">{address}</span>
          <.icon_button
            id={remove_id(@id, index)}
            icon="hero-x-mark"
            label={dgettext("dashboard_calendar_providers", "Remove %{address}", address: address)}
            variant={:danger}
            size={:sm}
            disabled={@saving}
            phx-click="remove_mailbox"
            phx-value-address={address}
            phx-target={@myself}
          />
        </li>
      </ul>

      <div :if={@error_for == :remove} class="mb-3">
        <Forms.field_error errors={List.wrap(@error)} id={"#{@id}-remove-error"} />
      </div>

      <form
        id={"#{@id}-add"}
        phx-submit="add_mailbox"
        phx-target={@myself}
        class="flex items-end gap-2"
        novalidate
      >
        <.input
          id={address_id(@id)}
          type="email"
          name="address"
          label={dgettext("dashboard_calendar_providers", "Add a mailbox")}
          value={@draft}
          placeholder="alex@example.com"
          errors={if @error_for == :add, do: List.wrap(@error), else: []}
          autocomplete="off"
          class="flex-1"
        />
        <.loading_button
          type="submit"
          variant={:secondary}
          loading={@saving}
          loading_text={dgettext("dashboard_calendar_providers", "Checking...")}
        >
          {dgettext("dashboard_calendar_providers", "Add")}
        </.loading_button>
      </form>
    </div>
    """
  end
end
