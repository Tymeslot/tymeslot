defmodule Tymeslot.MeetingTypes.Slugs do
  @moduledoc """
  Slug resolution and custom-slug management for meeting types.

  A meeting type's URL is identified by its *effective slug*: the custom slug
  when one has been set, otherwise a slug derived from the name. Custom slugs
  power private/direct booking links — a readable or randomised secret address
  that reaches a single meeting type without exposing the rest of a public page.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Ecto.Changeset
  alias Tymeslot.BookingPages
  alias Tymeslot.MeetingTypes.GroupAccess
  alias Tymeslot.MeetingTypes.MeetingTypeQueries
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.PaymentAccess
  alias Tymeslot.MeetingTypes.SlugRules
  alias Tymeslot.Repo

  @doc """
  Finds a meeting type by its effective slug.

  Resolves against active types only — including private ones, which carry no
  public listing but are still bookable through their direct link. An inactive
  type is therefore unreachable, which is what pauses a shared link when the
  organiser turns the type off. A paused group type
  (`Tymeslot.MeetingTypes.GroupAccess`) and a paid type whose host is not
  accepting payments (`Tymeslot.MeetingTypes.PaymentAccess`) are unreachable
  for the same reason.
  """
  @spec find_by_slug(integer(), String.t()) :: Ecto.Schema.t() | nil
  def find_by_slug(user_id, slug) do
    active =
      user_id
      |> MeetingTypeQueries.list_active_meeting_types()
      |> GroupAccess.reject_paused()
      |> PaymentAccess.reject_unsellable()

    # Prefer a type whose custom `slug` field is an exact match over one that
    # only matches via its name-derived slug. This prevents a public type from
    # shadowing a private type (or any other type with a custom slug) when both
    # would yield the same effective slug.
    Enum.find(active, fn mt -> mt.slug == slug end) ||
      Enum.find(active, fn mt -> effective_slug(mt) == slug end)
  end

  @doc "The slug that identifies a meeting type in its URL (`SlugRules.effective/1`)."
  @spec effective_slug(%{:name => String.t(), optional(atom()) => term()}) :: String.t()
  defdelegate effective_slug(meeting_type), to: SlugRules, as: :effective

  @doc "The slug a meeting type's name gives (`SlugRules.from_name/1`)."
  @spec to_slug(%{:name => String.t(), optional(atom()) => term()}) :: String.t()
  def to_slug(%{name: name}), do: SlugRules.from_name(name)

  @doc """
  The effective slug, used in URLs.
  """
  @spec to_duration_string(Ecto.Schema.t()) :: String.t()
  def to_duration_string(meeting_type) do
    effective_slug(meeting_type)
  end

  @doc """
  Generates a random, unguessable booking slug that does not collide with any of
  the user's existing meeting-type slugs. Used by the "randomise link" action to
  turn a readable link into a secret one (and to rotate a leaked link).
  """
  @spec generate_random_slug(integer()) :: String.t()
  def generate_random_slug(user_id) do
    taken = taken_slugs(user_id)

    Enum.find(Stream.repeatedly(&SlugRules.random/0), fn slug ->
      not MapSet.member?(taken, slug)
    end)
  end

  @doc """
  The custom slug a new type of the user's called `name` needs to have an
  address of its own: a random one when the address its name gives is empty,
  reserved, or already that of another of their meeting types or of one of
  their booking pages, and `nil` when it will do. For a type whose name the
  host did not choose, where `claim_address/1` would refuse the save over
  something they cannot change.
  """
  @spec slug_for_new(integer(), String.t()) :: String.t() | nil
  def slug_for_new(user_id, name) do
    slug = SlugRules.from_name(name)

    if slug == "" or SlugRules.reserved?(slug) or in_use?(user_id, slug) or
         BookingPages.slug_in_use?(user_id, slug),
       do: generate_random_slug(user_id)
  end

  @doc """
  Whether one of the user's meeting types (active or not) has `slug` as its
  effective slug, so its address is `/<username>/<slug>`.
  """
  @spec in_use?(integer(), String.t()) :: boolean()
  def in_use?(user_id, slug), do: MapSet.member?(taken_slugs(user_id), slug)

  # Normalises a user-supplied slug the same way the schema does: blank becomes
  # `nil` (derive from name), otherwise trimmed and downcased.
  defp normalize_slug(nil), do: nil

  defp normalize_slug(slug) when is_binary(slug) do
    case slug |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  @doc """
  Sets (or clears) a meeting type's custom booking slug.

  Pass `nil` or a blank string to revert to the name-derived slug, or to a
  random one when the name gives none. Changing the
  slug invalidates any link previously shared for this type, so callers must
  confirm intent before calling this. Returns `{:error, :slug_taken}` when the
  slug it would have is that of another of the user's meeting types or of one
  of their booking pages, checked as `claim_address/1` does.
  """
  @spec update_slug(Ecto.Schema.t(), String.t() | nil) ::
          {:ok, Ecto.Schema.t()} | {:error, :slug_taken | Ecto.Changeset.t()}
  def update_slug(meeting_type, slug) do
    attrs = %{slug: normalize_slug(slug)}
    changeset = MeetingTypeSchema.slug_changeset(meeting_type, attrs)

    Repo.transaction(fn ->
      with :ok <- claim(meeting_type, Changeset.apply_changes(changeset)),
           {:ok, updated} <- MeetingTypeQueries.update_meeting_type(changeset) do
        updated
      else
        {:error, clash} when clash in [:taken_by_page, :taken_by_type] ->
          Repo.rollback(:slug_taken)

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  @doc """
  Checks, inside the caller's transaction, that the effective slug
  `changeset` leaves its meeting type with is neither that of another of the
  owner's meeting types, active or not, nor the slug of one of their booking
  pages, which share `/<username>/<x>` with it
  (`Tymeslot.BookingPages.claim_meeting_type_slug/2`). An unchanged slug, and
  a changeset already invalid, are left alone. A clash is an error on the
  field the slug comes from: the custom slug, or else the name.

  No index can hold two types apart, as a slug derived from a name is not
  stored, so the check runs under the lock every address write of the
  profile takes. A user without a profile takes none, and has no public
  address for a type to clash at.
  """
  @spec claim_address(Changeset.t()) :: {:ok, Changeset.t()} | {:error, Changeset.t()}
  def claim_address(%Changeset{valid?: true, data: before} = changeset) do
    after_change = Changeset.apply_changes(changeset)

    case claim(before, after_change) do
      :ok ->
        {:ok, changeset}

      {:error, clash} ->
        field = if after_change.slug in [nil, ""], do: :name, else: :slug
        action = if before.id, do: :update, else: :insert
        {message, validation} = clash_error(clash)

        {:error,
         changeset
         |> Changeset.add_error(field, message, validation: validation)
         |> Map.put(:action, action)}
    end
  end

  def claim_address(changeset), do: {:ok, changeset}

  defp claim(before, after_change) do
    slug = effective_slug(after_change)

    if before.id != nil and effective_slug(before) == slug do
      :ok
    else
      # The page check takes the address lock, so it comes first.
      with :ok <- BookingPages.claim_meeting_type_slug(after_change.user_id, slug),
           do: check_other_types(before.id, after_change, slug)
    end
  end

  # A type of the very same name is left to the unique index on names, whose
  # error says what is wrong more plainly.
  defp check_other_types(id, %{user_id: user_id, name: name}, slug) do
    clash =
      user_id
      |> MeetingTypeQueries.list_all_meeting_types()
      |> Enum.find(&(&1.id != id and effective_slug(&1) == slug))

    if clash == nil or clash.name == name, do: :ok, else: {:error, :taken_by_type}
  end

  # Built at call time so the messages follow the caller's locale.
  defp clash_error(:taken_by_page) do
    {dgettext("errors", "is already the address of one of your booking pages"),
     :booking_page_slug}
  end

  defp clash_error(:taken_by_type) do
    {dgettext("errors", "is already the address of one of your meeting types"),
     :meeting_type_slug}
  end

  # The effective slugs of all the user's meeting types.
  defp taken_slugs(user_id) do
    user_id
    |> MeetingTypeQueries.list_all_meeting_types()
    |> MapSet.new(&effective_slug/1)
  end
end
