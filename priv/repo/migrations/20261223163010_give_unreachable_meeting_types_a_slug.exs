defmodule Tymeslot.Repo.Migrations.GiveUnreachableMeetingTypesASlug do
  @moduledoc """
  Gives a random custom slug to every meeting type whose name leaves it
  without an address of its own.

  A type without a custom slug takes its address from the ASCII letters and
  digits of its name or, when there are none, from the name's transliteration
  (`Tymeslot.MeetingTypes.SlugRules`). Among the types with no ASCII letter or
  digit in their name, most are reachable under their transliteration
  ("Консультація" at `konsultatsiia`) and are left alone. The rest get a slug:

    * those nothing can be spelt from (emoji, a script without a
      transliteration), whose address would be empty;
    * those whose transliteration is reserved, or already leads somewhere
      else: to a booking page of the same host, to the redirect a renamed
      page left, or to another of the host's types. A type whose address does
      not come from transliteration keeps it; between two that do, the older.

  No shared link changes: a type of this kind had no address before it was
  transliterated. Switched-off and archived types are included, as they can
  be switched on again.

  The rows are read in batches and each is written on its own, only while it
  still has no slug and the same name, so a run interrupted part way, or
  repeated, is safe. `down/0` removes nothing: a slug given here may have been
  shared since.

  The slug rules are copied here as they stand, so the migration means the
  same whatever they become. They run in Elixir because PostgreSQL neither
  folds case nor strips accents as Elixir does.
  """

  use Ecto.Migration

  # A backfill of single rows, outside a transaction so that no lock is held
  # across the table.
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed

  @disable_ddl_transaction true
  @disable_migration_lock true

  @batch 500
  @max_length 80
  @reserved ~w(poll series thank-you)

  @letters ~w(
    ä=ae ö=oe ü=ue ß=ss ł=l đ=d ø=o æ=ae œ=oe
    а=a б=b в=v г=h ґ=g д=d е=e є=ie ж=zh з=z и=y і=i ї=i й=i к=k
    л=l м=m н=n о=o п=p р=r с=s т=t у=u ф=f х=kh ц=ts ч=ch ш=sh
    щ=shch ь= ю=iu я=ia ё=e ы=y э=e ъ= '= ’= ʼ=
  )
  @spelt_out Map.new(@letters, fn pair -> pair |> String.split("=") |> List.to_tuple() end)
  @spelt_out_keys Map.keys(@spelt_out)
  @word_initial %{"є" => "ye", "ї" => "yi", "й" => "y", "ю" => "yu", "я" => "ya"}

  def up, do: backfill(0)

  def down, do: :ok

  defp backfill(after_id) do
    %{rows: rows} =
      repo().query!(
        """
        SELECT id, user_id, name
        FROM meeting_types
        WHERE id > $1 AND coalesce(slug, '') = '' AND name !~ '[A-Za-z0-9]'
        ORDER BY id
        LIMIT $2
        """,
        [after_id, @batch]
      )

    if rows != [] do
      give_slugs(rows)
      [last_id | _rest] = List.last(rows)
      backfill(last_id)
    end
  end

  defp give_slugs(rows) do
    user_ids = rows |> Enum.map(fn [_id, user_id, _name] -> user_id end) |> Enum.uniq()
    pages = page_addresses(user_ids)
    holders = type_addresses(user_ids)

    for [id, user_id, name] <- rows do
      {_source, address} = address(nil, name)
      key = {user_id, address}

      if address == "" or address in @reserved or MapSet.member?(pages, key) or
           Map.get(holders, key) != id,
         do: give_slug(id, name)
    end
  end

  defp give_slug(id, name) do
    repo().query!(
      """
      UPDATE meeting_types
      SET slug = $1, updated_at = now() AT TIME ZONE 'UTC'
      WHERE id = $2 AND name = $3 AND coalesce(slug, '') = ''
      """,
      [8 |> :crypto.strong_rand_bytes() |> Base.encode32(case: :lower, padding: false), id, name]
    )
  end

  # The addresses the hosts' booking pages hold, and those their renamed
  # pages left, which redirect. Both are read before a type's.
  defp page_addresses(user_ids) do
    %{rows: rows} =
      repo().query!(
        """
        SELECT p.user_id, lower(held.slug)
        FROM profiles p
        JOIN (
          SELECT profile_id, slug FROM booking_pages
          UNION ALL
          SELECT profile_id, slug FROM booking_page_redirects
        ) held ON held.profile_id = p.id
        WHERE p.user_id = ANY($1::bigint[])
        """,
        [user_ids]
      )

    MapSet.new(rows, fn [user_id, slug] -> {user_id, slug} end)
  end

  # The type that keeps each address of the hosts': `{user_id, address}` to
  # the type's id.
  defp type_addresses(user_ids) do
    %{rows: rows} =
      repo().query!(
        "SELECT id, user_id, slug, name FROM meeting_types WHERE user_id = ANY($1::bigint[])",
        [user_ids]
      )

    rows
    |> Enum.map(fn [id, user_id, slug, name] ->
      {source, address} = address(slug, name)
      {{user_id, address}, {source, id}}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {key, claims} ->
      {_source, id} = Enum.min_by(claims, fn {source, id} -> {source == :spelt, id} end)
      {key, id}
    end)
  end

  defp address(slug, _name) when is_binary(slug) and slug != "", do: {:own, String.downcase(slug)}

  defp address(_no_slug, name) do
    case name |> String.downcase() |> hyphenate() do
      "" -> {:spelt, name |> spell() |> shorten()}
      ascii -> {:own, ascii}
    end
  end

  defp spell(name) do
    name
    |> String.normalize(:nfc)
    |> String.downcase()
    |> spell_by_position()
    |> String.replace(@spelt_out_keys, &Map.fetch!(@spelt_out, &1))
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{Mn}/u, "")
    |> hyphenate()
  end

  defp spell_by_position(name) do
    ~r/(?<![\p{L}\p{M}])(?<!\p{L}['’ʼ])[єїйюя]/u
    |> Regex.replace(name, &Map.fetch!(@word_initial, &1))
    |> String.replace("зг", "zgh")
  end

  defp hyphenate(text), do: text |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")

  defp shorten(slug) when byte_size(slug) <= @max_length, do: slug

  defp shorten(slug) do
    cut = binary_part(slug, 0, @max_length)

    case :binary.matches(cut, "-") do
      [] -> cut
      matches -> cut |> binary_part(0, matches |> List.last() |> elem(0)) |> String.trim("-")
    end
  end
end
