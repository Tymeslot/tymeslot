defmodule Tymeslot.MeetingTypes.AddressRepair do
  @moduledoc """
  Gives every meeting type an address of its own.

  A save checks the address against the host's other types
  (`Tymeslot.MeetingTypes.Slugs.claim_address/1`), but types saved before that
  check can share one: a derived address is not stored, so no index holds them
  apart, and "1:1 Coaching" and "1-1 Coaching" both give `1-1-coaching`. A
  shared address opens one of them, whichever card or link was followed.

  The type the address opens today (`Slugs.find_by_slug/2`) keeps it, so every
  shared link goes on opening what it opens now, and each other one gets a
  random custom link. When the address opens none of them, all being switched
  off or unable to take bookings, it stays with one a booker could soonest
  reach: a type that is switched on before one that is not, then the one whose
  custom link it is, then the host's own order.

  It runs once by itself, on the first boot after the upgrade, through
  `Tymeslot.Workers.RepairMeetingTypeAddressesWorker`. It has to run in the
  running application because which type an address opens depends on the
  configured feature checker (`Tymeslot.Features`), which a migration cannot
  ask. Running it again is safe: it finds no shared address.
  """

  require Logger

  alias Tymeslot.BookingPages
  alias Tymeslot.Features
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingTypes.AddressRepairQueries
  alias Tymeslot.MeetingTypes.MeetingTypeQueries
  alias Tymeslot.MeetingTypes.Slugs
  alias Tymeslot.Repo

  @batch 500

  @type report :: %{moved: non_neg_integer(), failed_hosts: non_neg_integer()}

  @doc """
  Separates every shared address, host by host, each in a transaction of its
  own. Returns how many types were given a link and how many hosts could not
  be repaired, who are left as they were.
  """
  @spec run() :: report()
  def run do
    report = sweep(0, %{moved: 0, failed_hosts: 0})
    Logger.info("Meeting type address repair finished", Map.to_list(report))
    report
  end

  defp sweep(after_id, report) do
    case AddressRepairQueries.user_ids_with_several(after_id, @batch) do
      [] ->
        report

      user_ids ->
        report = user_ids |> hosts_sharing() |> Enum.reduce(report, &repair_host/2)
        sweep(List.last(user_ids), report)
    end
  end

  defp hosts_sharing(user_ids) do
    user_ids
    |> AddressRepairQueries.list_address_sources()
    |> Enum.frequencies_by(&{&1.user_id, Slugs.effective_slug(&1)})
    |> Enum.filter(fn {_address, count} -> count > 1 end)
    |> Enum.map(fn {{user_id, _slug}, _count} -> user_id end)
    |> Enum.uniq()
  end

  defp repair_host(user_id, report) do
    result =
      with :ok <- check_access_known(user_id),
           do: Repo.transaction(fn -> separate(user_id) end)

    case result do
      {:ok, moved} ->
        %{report | moved: report.moved + moved}

      {:error, reason} ->
        Logger.warning("Shared meeting type addresses not repaired",
          user_id: user_id,
          reason: LogFormat.reason(reason)
        )

        %{report | failed_hosts: report.failed_hosts + 1}
    end
  end

  # A failed access check reads as no access in `Slugs.find_by_slug/2`. That
  # passes by itself on a page, but here it would hand the address to another
  # type for good.
  defp check_access_known(user_id) do
    unknown = {:error, :feature_access_checker_failed}

    answers =
      Enum.map([:group_bookings_allowed, :meeting_payments], &Features.check_access(user_id, &1))

    if unknown in answers, do: unknown, else: :ok
  end

  # The types are read under the lock every address write takes, so none
  # changes its address between being read here and being moved.
  defp separate(user_id) do
    :ok = BookingPages.lock_addresses(user_id)

    user_id
    |> MeetingTypeQueries.list_all_meeting_types()
    |> Enum.group_by(&Slugs.effective_slug/1)
    |> Enum.filter(&match?({_address, [_one, _another | _rest]}, &1))
    |> Enum.flat_map(fn {address, types} -> types -- [keeper(user_id, address, types)] end)
    |> Enum.map(&move/1)
    |> length()
  end

  defp keeper(user_id, address, types) do
    opened = Slugs.find_by_slug(user_id, address)

    Enum.find(types, &(opened != nil and &1.id == opened.id)) ||
      Enum.min_by(types, &{not &1.is_active, &1.slug != address})
  end

  defp move(type) do
    case Slugs.update_slug(type, Slugs.generate_random_slug(type.user_id)) do
      {:ok, _moved} ->
        Logger.info("Meeting type given a link of its own",
          user_id: type.user_id,
          meeting_type_id: type.id
        )

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end
end
