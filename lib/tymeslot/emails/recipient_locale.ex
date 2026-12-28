defmodule Tymeslot.Emails.RecipientLocale do
  @moduledoc """
  Resolves the locale an email renders in, and runs the render inside it.

  Emails are rendered outside any request. The Oban worker hands each send to a
  fresh `Task.Supervisor` process whose Gettext locale is unset, so `dgettext/2`
  resolves against `default_locale/0` no matter who the recipient is. An email
  that does not establish a locale is therefore not "locale-agnostic" — it is
  silently English. Every user-facing email must wrap its rendering (subject
  included) in one of the functions here.

  The locale belongs to the **recipient**, never to whoever triggered the send.
  An admin changing a user's address, or a webhook cancelling a booking, must
  still produce mail in the reader's language.

  The same goes for the form of address (German *Sie* or *du*,
  `Tymeslot.AddressForm`). Mail to a guest is in the form their host chose
  (`with_guest/3`, `guest_form/1`); mail to a host or any other registered user
  is in each language's usual form (`with_host/2`, `with_user_locale/2`,
  `with_user_id_locale/2`), even when it is built while a guest's copy renders.

  Booking mail to the attendee resolves its locale from the meeting
  (`attendee_locale/1`). Everything addressed to a registered user (account,
  auth and calendar mail, and the organiser's copy of booking mail) reads two
  columns in turn:

    1. `users.locale`, the interface language the user chose. NULL means "no
       explicit choice": the web layer follows their browser, which an email
       cannot ask.
    2. `users.detected_locale`, the language that browser last asked for,
       recorded at sign-up and on their visits.

  With neither, the mail renders in the admin default locale.
  """

  alias Tymeslot.AddressForm
  alias Tymeslot.Auth
  alias Tymeslot.Locales
  alias Tymeslot.Profiles.GuestAddress

  @doc """
  Runs `fun` for a guest: with the Gettext locale `locale` (`attendee_locale/1`)
  and the form of address `form` (`guest_form/1`), restoring both afterwards.
  """
  @spec with_guest(String.t(), AddressForm.form() | nil, (-> result)) :: result when result: var
  def with_guest(locale, form, fun),
    do:
      AddressForm.with_form(form, fn -> Gettext.with_locale(TymeslotWeb.Gettext, locale, fun) end)

  @doc """
  Runs `fun` for the host, whose locale is already resolved
  (`organizer_locale/1`): with the Gettext locale `locale` and each language's
  usual form of address.
  """
  @spec with_host(String.t(), (-> result)) :: result when result: var
  def with_host(locale, fun),
    do:
      AddressForm.with_form(nil, fn -> Gettext.with_locale(TymeslotWeb.Gettext, locale, fun) end)

  @doc """
  Runs `fun` with the Gettext locale set to `user`'s and the usual form of
  address, restoring both afterwards.

  Accepts any map carrying an optional `:locale` and `:detected_locale`, so it
  works with both `User` structs and the looser
  `t:Tymeslot.Emails.EmailService.user_map/0`.
  """
  @spec with_user_locale(map(), (-> result)) :: result when result: var
  def with_user_locale(user, fun) do
    with_host(locale_for(user), fun)
  end

  @doc """
  Runs `fun` with the Gettext locale of the user identified by `user_id` and
  the usual form of address.

  For senders that hold only an id — calendar mail keys off `organizer_user_id`.
  An unknown or `nil` id falls back to the default locale: a sync-failure alert
  must still go out even if the owner row has since been deleted.
  """
  @spec with_user_id_locale(term(), (-> result)) :: result when result: var
  def with_user_id_locale(user_id, fun) do
    with_host(locale_for_user_id(user_id), fun)
  end

  @doc """
  The locale to render for `user`: their chosen one, else the detected one,
  skipping either when unset or unsupported, else the default.
  """
  @spec locale_for(map()) :: String.t()
  def locale_for(user) do
    Locales.resolve(
      [Map.get(user, :locale), Map.get(user, :detected_locale)],
      Locales.admin_default_locale(),
      :admin
    )
  end

  @doc """
  The locale for the organiser's copy of a booking email.

  `Tymeslot.Emails.AppointmentBuilder` resolves it once per payload, from the
  organiser's account (`locale_for/1`), as `:organizer_locale`. A payload
  built without it, or carrying one the instance no longer supports, falls back
  to the default locale, as a user whose language is unknown does.
  """
  @spec organizer_locale(map()) :: String.t()
  def organizer_locale(%{organizer_locale: locale}), do: locale_for(%{locale: locale})
  def organizer_locale(_details), do: Locales.admin_default_locale()

  @doc """
  The locale for the attendee's copy of a booking email: the meeting's or the
  payload's `attendee_locale`, or, when that is missing or no longer
  supported, the booking pages' fallback (`Locales.booking_default_locale/0`),
  as a visitor whose language is unknown gets on the booking page.
  """
  @spec attendee_locale(map()) :: String.t()
  def attendee_locale(%{attendee_locale: locale}) when is_binary(locale) do
    if Locales.acceptable?(locale, :booking), do: locale, else: Locales.booking_default_locale()
  end

  def attendee_locale(_details), do: Locales.booking_default_locale()

  @doc """
  The form of address for the guests of the host `details` name: the one the
  payload was built with (`:address_form`, resolved once for all its
  recipients), or, for a meeting or a payload without one, that of the host
  `organizer_user_id`, which costs a query.
  """
  @spec guest_form(map()) :: AddressForm.form() | nil
  def guest_form(%{address_form: form}), do: form
  def guest_form(details), do: GuestAddress.for_host(Map.get(details, :organizer_user_id))

  @doc "The locale to render for the user identified by `user_id`."
  @spec locale_for_user_id(term()) :: String.t()
  def locale_for_user_id(nil), do: Locales.admin_default_locale()

  def locale_for_user_id(user_id) do
    case Auth.get_user(user_id) do
      {:ok, user} -> locale_for(user)
      {:error, :not_found} -> Locales.admin_default_locale()
    end
  end
end
