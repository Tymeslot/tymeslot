defmodule Mix.Tasks.Tymeslot.SyncBrandNames do
  @moduledoc """
  Regenerates `priv/reserved_usernames/wikidata_brands.txt`, the
  well-known companies and online services that
  `Tymeslot.Profiles.BrandNames` refuses as a whole username, from Wikidata.

  Wikidata is CC0 (public domain), so the generated list can be committed
  to an AGPL repository.

  ## Usage

      mix tymeslot.sync_brand_names   # rewrite the file, print what changed

  Requires network access to https://qlever.dev and https://publicsuffix.org.
  Review the diff before committing it: a name that is an everyday word with
  no value to an impersonator belongs in `@ignored` below.

  ## What it fetches

  `@query` takes every business, website or online service (and every
  company or corporation with an industry) that has an official website and
  at least 20 Wikipedia and sister-project sitelinks, minus universities,
  government bodies, places, clubs, parties and hospitals. It runs in
  seconds on QLever's Wikidata endpoint, which serves the same data.
  query.wikidata.org times out on it as a single query; should QLever be
  unavailable, the same result can be had there in two stages: list the
  subclasses of each root class with one `wdt:P279*` query per root, then
  query the items of those classes in chunks of about 1,500 classes, one
  chunk at a time with a pause between them to stay within its CPU budget.

  ## What it keeps

  For each entity, its English label (or its language-neutral `mul` label
  when it has no English one) with legal-form suffixes removed (`Apple Inc.`
  is `apple`), and the registrable label of each official website's domain
  (`www.facebook.com` is `facebook`), found with the public suffix list. A
  website on a brand's own top-level domain (`home.barclays`) gives that
  domain instead. Names are lowercased and stripped to letters and digits.
  Names shorter than four characters are dropped: the hand-curated tier
  (`phishing_targets.txt`) covers short brands such as `dhl`, and exact
  matching of every three-letter acronym would refuse half of them.
  """

  use Mix.Task

  alias Req.Request

  @shortdoc "Regenerate the Wikidata brand list that usernames may not match"

  @endpoint "https://qlever.dev/api/wikidata"
  @public_suffix_url "https://publicsuffix.org/list/public_suffix_list.dat"
  @user_agent "Tymeslot brand-name sync (https://github.com/Tymeslot/tymeslot)"
  @path Path.expand("../../../../priv/reserved_usernames/wikidata_brands.txt", __DIR__)
  @min_length 4
  @min_names 3000

  @query """
  PREFIX wd: <http://www.wikidata.org/entity/>
  PREFIX wdt: <http://www.wikidata.org/prop/direct/>
  PREFIX wikibase: <http://wikiba.se/ontology#>
  PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#>
  SELECT ?item (COALESCE(?en, ?mul) AS ?label) ?links (GROUP_CONCAT(DISTINCT STR(?site); SEPARATOR=" ") AS ?sites) WHERE {
    {
      # Businesses (enterprise, public company, bank, ... all sit under Q4830453),
      # websites, online services and crypto exchanges.
      VALUES ?root { wd:Q4830453 wd:Q35127 wd:Q19967801 wd:Q1668024 wd:Q193424 wd:Q25401607 }
      ?item wdt:P31/wdt:P279* ?root .
    } UNION {
      # "company"/"corporation" only together with an industry: their subclass
      # trees also hold municipalities (French communes, US cities).
      VALUES ?co { wd:Q783794 wd:Q167037 }
      ?item wdt:P31/wdt:P279* ?co ; wdt:P452 [] .
    }
    ?item wikibase:sitelinks ?links .
    FILTER(?links >= 20)
    ?item wdt:P856 ?site .
    # Drop universities, government bodies, places, sports clubs, parties, hospitals,
    # which Wikidata often also types as businesses.
    MINUS {
      VALUES ?bad { wd:Q2385804 wd:Q327333 wd:Q7188 wd:Q56061 wd:Q486972 wd:Q847017 wd:Q12973014 wd:Q7278 wd:Q16917 }
      ?item wdt:P31/wdt:P279* ?bad .
    }
    # Many items carry their name only as a "mul" (default for all languages) label.
    OPTIONAL { ?item rdfs:label ?en . FILTER(LANG(?en) = "en") }
    OPTIONAL { ?item rdfs:label ?mul . FILTER(LANG(?mul) = "mul") }
  }
  GROUP BY ?item ?en ?mul ?links
  ORDER BY DESC(?links)
  """

  # Legal forms, matched at the end of a label, repeatedly
  # (`Volkswagen Group AG`).
  @legal_suffix ~r/[\s,]+(?:inc|incorporated|ltd|limited|plc|p\.l\.c|ag|gmbh|kgaa|s\.?a|s\.?a\.?s|s\.?p\.?a|se|corp|corporation|co|company|llc|l\.l\.c|n\.?v|b\.?v|oyj|ab|asa|a\/s|as|k\.?k|pjsc|jsc|ojsc|pao|bhd|berhad|pty|tbk|holdings?|group|&\s*co)\.?\s*$/iu

  # Everyday words and surnames the query yields that no impersonator gains
  # from: refusing them would only take ordinary links from people. Brands
  # that phishing pages do imitate stay, everyday word or not (`target`,
  # `shell`, `orange`, `signal`): those are refused as a whole username only.
  @ignored ~w(
    alpha alpine anti archive arena atlantic axis bones boss boston brave
    brother cambridge candy carnival carrier cell change character chess
    citizen columbia consequence continental costa creative creatures
    criterion deadline democrats dice diesel dish edge engine example family
    flex fortune future gallery games gateway gene genesis genius global goal
    group guess head heart heritage here honor hudson independent industry
    international investor joins kick king last legendary level lightning
    lincoln mail marshall mars massive matrix medium mega musical national
    news next omega opera order palm penguin penny people pictures pilot
    pioneer post princess racing rail railway rare regional rugby sail salon
    scale scratch seat securities shaft sharp sigma singer smart spirit state
    stockholm stripes sunrise supreme tech time today tommy travelers trigger
    triumph unity variety vice washington wicked wilson
  )

  @impl Mix.Task
  def run(_args) do
    Application.ensure_all_started(:req)

    suffixes = fetch_public_suffixes!()
    entities = fetch_entities!()
    names = names(entities, suffixes)

    if map_size(names) < @min_names do
      Mix.raise("Only #{map_size(names)} names came back; refusing to trust that")
    end

    previous = read_previous()
    current = names |> Map.keys() |> MapSet.new()
    report(MapSet.difference(current, previous), MapSet.difference(previous, current))

    write!(names, length(entities))

    Mix.shell().info(
      "Wrote #{map_size(names)} names from #{length(entities)} Wikidata entities. " <>
        "Review and commit the diff."
    )
  end

  defp fetch_entities! do
    body =
      @endpoint
      |> post!(form: [query: @query], headers: [accept: "application/sparql-results+json"])
      |> JSON.decode!()

    for binding <- body["results"]["bindings"] do
      %{
        qid: binding["item"]["value"] |> String.split("/") |> List.last(),
        label: get_in(binding, ["label", "value"]) || "",
        links: String.to_integer(binding["links"]["value"]),
        sites: String.split(get_in(binding, ["sites", "value"]) || "")
      }
    end
  end

  # The public suffix rules, as `{rules, wildcards, exceptions}`. Rules
  # outside ASCII are skipped: the official websites Wikidata gives are
  # written in ASCII, an internationalised domain in its punycode form.
  defp fetch_public_suffixes! do
    lines =
      @public_suffix_url
      |> get!()
      |> String.split("\n")
      |> Enum.map(&(&1 |> String.split() |> List.first("")))
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "//") or not ascii?(&1)))

    Enum.reduce(lines, {MapSet.new(), MapSet.new(), MapSet.new()}, fn
      "!" <> rule, {rules, wild, exc} -> {rules, wild, MapSet.put(exc, rule)}
      "*." <> rule, {rules, wild, exc} -> {rules, MapSet.put(wild, rule), exc}
      rule, {rules, wild, exc} -> {MapSet.put(rules, rule), wild, exc}
    end)
  end

  defp ascii?(string), do: string =~ ~r/\A[\x21-\x7e]+\z/

  defp names(entities, suffixes) do
    for entity <- entities,
        name <- entity_names(entity, suffixes),
        String.length(name) >= @min_length,
        name not in @ignored,
        reduce: %{} do
      acc -> Map.update(acc, name, entity, &if(&1.links >= entity.links, do: &1, else: entity))
    end
  end

  defp entity_names(%{label: label, sites: sites}, suffixes) do
    name = label |> strip_legal_suffixes() |> normalise()
    domains = Enum.map(sites, &domain_name(&1, name, suffixes))
    Enum.uniq([name | domains])
  end

  defp strip_legal_suffixes(label) do
    stripped = label |> String.replace(@legal_suffix, "") |> String.trim()
    if stripped == label, do: label, else: strip_legal_suffixes(stripped)
  end

  defp normalise(nil), do: ""

  defp normalise(text) do
    text
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]/, "")
  end

  defp domain_name(url, name, suffixes) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) ->
        labels = host |> String.downcase() |> String.trim_trailing(".") |> String.split(".")
        top_level = List.last(labels)

        # A brand that runs its own top-level domain (about.google,
        # home.barclays) is named by it, not by the label in front of it.
        if String.length(top_level) > 3 and String.contains?(name, top_level),
          do: top_level,
          else: normalise(registrable_label(labels, suffixes))

      _no_host ->
        ""
    end
  end

  # The label just in front of the longest public suffix of `labels`.
  defp registrable_label(labels, {rules, wild, exc}) do
    count = length(labels)

    suffix_start =
      Enum.find(0..(count - 1), count - 1, fn i ->
        suffix = labels |> Enum.drop(i) |> Enum.join(".")
        parent = labels |> Enum.drop(i + 1) |> Enum.join(".")

        MapSet.member?(exc, suffix) or MapSet.member?(rules, suffix) or
          (i + 1 < count and MapSet.member?(wild, parent))
      end)

    suffix_start =
      if MapSet.member?(exc, labels |> Enum.drop(suffix_start) |> Enum.join(".")),
        do: suffix_start + 1,
        else: suffix_start

    if suffix_start == 0, do: nil, else: Enum.at(labels, suffix_start - 1)
  end

  defp read_previous do
    case File.read(@path) do
      {:ok, body} ->
        body
        |> String.split("\n")
        |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
        |> MapSet.new(&(&1 |> String.split("\t") |> hd()))

      {:error, _reason} ->
        MapSet.new()
    end
  end

  defp report(added, removed) do
    Mix.shell().info("+ #{MapSet.size(added)} added: #{preview(added)}")
    Mix.shell().info("- #{MapSet.size(removed)} removed: #{preview(removed)}")
  end

  defp preview(names) do
    {shown, rest} = names |> Enum.sort() |> Enum.split(12)
    Enum.join(shown, ", ") <> if(rest == [], do: "", else: ", … (#{length(rest)} more)")
  end

  defp write!(names, entity_count) do
    header = """
    # Well-known companies and online services. Tymeslot.Profiles.BrandNames
    # refuses a new username that is exactly one of these names (after folding
    # look-alikes), unless the instance turns brand protection off
    # (config :tymeslot, :reserve_brand_usernames).
    #
    # Generated by `mix tymeslot.sync_brand_names`; do not edit by hand, add
    # a name to ignore to the task's @ignored list instead.
    #
    # Source: Wikidata (https://www.wikidata.org), queried through QLever
    # (#{@endpoint}).
    # Licence: CC0 1.0 (Wikidata's structured data is in the public domain).
    # Fetched: #{Date.utc_today()}, #{entity_count} entities, #{map_size(names)} names.
    # Each line is a name and the Wikidata item it came from (the one with the
    # most sitelinks where several give the same name).
    #
    # Query:
    #{Enum.map_join(String.split(@query, "\n", trim: true), "\n", &("#   " <> &1))}

    """

    lines =
      names
      |> Enum.sort_by(fn {name, _entity} -> name end)
      |> Enum.map_join("\n", fn {name, entity} -> name <> "\t" <> entity.qid end)

    File.write!(@path, header <> lines <> "\n")
  end

  defp get!(url), do: request!(Req.new(url: url, method: :get))
  defp post!(url, opts), do: request!(Req.new([url: url, method: :post] ++ opts))

  defp request!(request) do
    request = Req.merge(request, receive_timeout: 120_000, retry: :transient, decode_body: false)
    request = Request.put_header(request, "user-agent", @user_agent)

    case Req.request(request) do
      {:ok, %Req.Response{status: 200, body: body}} ->
        body

      {:ok, %Req.Response{status: status}} ->
        Mix.raise("#{request.url} returned HTTP #{status}")

      {:error, reason} ->
        Mix.raise("Could not reach #{request.url}: #{Exception.message(reason)}")
    end
  end
end
