defmodule Tymeslot.Profiles.ServiceNames do
  @moduledoc """
  Whether a username would let its booking page pass for the service's own
  desk: `support`, `helpdesk`, `security-team` and the like, in every
  language the interface speaks.

  A username is the path of its host's public booking page on the
  instance's own domain, and the profile behind it names the sender of every
  booking email, so an account at `/supp0rt` could speak for the instance.

  A username is refused when it is one of these words, or is made only of
  them (`support-team`). A number beside them changes nothing: `support-2`
  and `support24` still read as the desk. Names are compared as look-alike skeletons
  (`Tymeslot.Profiles.BrandNames.Lookalikes`), so `supp0rt`, `sup-port` and
  `adm1n` read as the word they imitate. Beside any other word they are
  free: `anna-support-coach` and `teamwork` pass for nobody's desk.

  The list is kept short, and misspellings are listed by hand rather than
  matched by edit distance: many ordinary names and surnames are one letter
  away from a word here.
  """

  alias Tymeslot.Profiles.BrandNames.Lookalikes

  @words ~w(
    support help helpdesk helpline admin administrator security billing
    contact official team service customerservice customersupport
    desk supportdesk servicedesk center centre helpcenter helpcentre
    supportcenter supportcentre customer care customercare staff
    account accounts login verify verification

    suport supprt suppport supportt helpdesc offical oficial

    hilfe kundenservice kundendienst kundensupport sicherheit kontakt offiziell
    abrechnung

    aide assistance equipe securite officiel facturation

    ayuda soporte seguridad equipo contacto facturacion

    ajuda suporte seguranca contato faturamento faturacao equipa

    aiuto assistenza supporto sicurezza contatto contatti ufficiale fatturazione
    squadra

    pomoc wsparcie obsluga bezpieczenstwo oficjalny rozliczenia zespol

    podpora napoveda bezpecnost oficialni fakturace

    klantenservice hulp ondersteuning beveiliging officieel facturatie

    pidtrymka dopomoha bezpeka komanda
  )

  @skeletons MapSet.new(@words, &Lookalikes.skeleton/1)

  @doc "Whether `username` reads as the service itself: one of its words, or only its words."
  @spec impersonates?(String.t()) :: boolean()
  def impersonates?(username) when is_binary(username) do
    parts = username |> String.downcase() |> String.split(~r/[^a-z0-9]+/, trim: true)

    service_word?(username) or service_words?(Enum.reject(parts, &(&1 =~ ~r/\A[0-9]+\z/)))
  end

  defp service_words?(parts), do: parts != [] and Enum.all?(parts, &numbered_service_word?/1)

  # A digit can stand for a letter (`supp0rt`), so the part is read whole first.
  defp numbered_service_word?(part),
    do: service_word?(part) or service_word?(String.replace(part, ~r/[0-9]+\z/, ""))

  defp service_word?(text),
    do: text |> Lookalikes.skeletons() |> Enum.any?(&MapSet.member?(@skeletons, &1))
end
