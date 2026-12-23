defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.PackageHandlers do
  @moduledoc """
  The form's side of selling a group type's fixed dates as one package
  (`Tymeslot.MeetingTypes.SeriesSettings.package?/1`): the choice between
  each date on its own and all of them together (`choose/2`), and where the
  package stands (`status/2`).

  The choice is the form's `:series` mode, `:package` or none, saved like
  every other setting. It is refused while anyone is booked on the dates:
  the bookings are read again at the click, and
  `Tymeslot.MeetingTypes.FixedDates.check_package_kept/2` decides once more
  as the type is saved.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.MeetingTypes.SeriesSettings

  alias TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.{
    Autosave,
    SeriesHandlers,
    SessionHandlers
  }

  @typedoc """
  What a package's host has to know about its dates: `:booked` or `:held`
  (none can be added or cancelled, `PackageDates.lock/2`), `:started` (none can be added), `:too_few` or
  `:too_many` to be bookable, `:closed` (registration for one is over, so
  none can be booked), or nil.
  """
  @type status :: PackageDates.lock() | :started | :too_few | :too_many | :closed | nil

  @doc "Whether the form holds the type as a package."
  @spec package?(map()) :: boolean()
  def package?(%{series: series}), do: SeriesSettings.package?(series)
  def package?(_assigns), do: false

  @doc "Whether the form's type is a package someone is booked on, or is booking."
  @spec locked?(map()) :: boolean()
  def locked?(assigns), do: package?(assigns) and Map.get(assigns, :dates_lock) != nil

  @doc """
  Applies `choose_dates_booked`: `"package"` for all dates together, in
  place of any series set up before, or `"each"` for each on its own, which
  leaves a series of picked dates as it is.
  """
  @spec choose(map(), Socket.t()) :: Socket.t()
  def choose(%{"choice" => choice}, %{assigns: assigns} = socket)
      when choice in ~w(each package) do
    if choice == "package" != package?(assigns) and sessions?(assigns),
      do: socket |> SessionHandlers.assign_sessions() |> switch(choice),
      else: socket
  end

  def choose(_params, socket), do: socket

  defp sessions?(assigns),
    do: assigns.is_edit and assigns.fixed_dates == true and assigns.group_bookings_enabled

  defp switch(%{assigns: %{dates_lock: lock}} = socket, _choice) when lock != nil, do: socket
  defp switch(socket, "each"), do: socket |> clear() |> save()

  defp switch(socket, "package") do
    if SeriesHandlers.package_conflict(socket.assigns),
      do: socket,
      else: socket |> put_mode(:package) |> save()
  end

  # Someone may book between the check and the save, which then refuses the
  # change: the form goes back to what is stored, beside the reason.
  defp save(socket) do
    saved = Autosave.maybe_run(socket)

    if Map.has_key?(saved.assigns.form_errors, :series_mode),
      do: saved |> put_mode(saved.assigns.type.series_mode) |> SessionHandlers.assign_sessions(),
      else: saved
  end

  @doc """
  Ends the form's package, if it is one, without saving: for a type that is
  about to stop offering planned dates, which a package is made of.
  """
  @spec clear(Socket.t()) :: Socket.t()
  def clear(socket), do: if(package?(socket.assigns), do: put_mode(socket, nil), else: socket)

  defp put_mode(socket, mode),
    do: assign(socket, :series, %{socket.assigns.series | series_mode: mode})

  @doc "Where a package with the dates `rows` (`SessionHandlers.rows/1`) stands."
  @spec status([map()], PackageDates.lock()) :: status()
  def status(_rows, lock) when lock != nil, do: lock

  def status(rows, _unlocked) do
    count = length(rows)

    cond do
      Enum.any?(rows, & &1.past?) -> :started
      count < SeriesSettings.count_bounds().first -> :too_few
      count > SeriesSettings.count_bounds().last -> :too_many
      Enum.any?(rows, &(not &1.open?)) -> :closed
      true -> nil
    end
  end
end
