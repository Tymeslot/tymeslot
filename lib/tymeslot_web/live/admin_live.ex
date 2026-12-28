defmodule TymeslotWeb.AdminLive do
  @moduledoc """
  Self-hosted admin control panel. One `live_action` per tab:

    * the settings tabs (`:authentication`, `:email`, `:general`) each render
      the sections `TymeslotWeb.AdminLive.Tabs` assigns them. A saved value
      outranks the application config, but not a set environment variable:
      a setting that variable fixes is shown greyed out.
    * `:users` — list users with counts at the top, invite a user by email,
      and promote/demote admin actions.

  Mounted under `/admin` with the `RequireAdminUiEnabled` + `RequireAdmin`
  plugs on the static path and the `EnsureAdminHook` on_mount on the live
  socket. Returning here from a non-admin context 404s rather than 403s.

  `/admin` resolves to `:authentication`; each tab's rendering lives in its own
  component module under `TymeslotWeb.AdminLive.Components.*`. This module
  owns the LiveView callbacks, data loading, and event handling.
  """

  use TymeslotWeb, :live_view
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AppSettings
  alias Tymeslot.Auth.AdminRoles
  alias Tymeslot.Auth.Invitations
  alias Tymeslot.Emails.Branding
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Locales
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileSchema
  alias TymeslotWeb.AdminLive.Components.{Layout, Settings, Users}
  alias TymeslotWeb.AdminLive.{Formatters, UserActions}

  require Logger

  # A 300px-wide PNG lands far under this; the cap is a backstop against a
  # client that ignores the hook and posts something else entirely. The sole
  # declaration of the limit: it feeds `allow_upload/3` below, the interpolated
  # "too large" message, and (via `Settings.email_logo_row/1`'s `max_bytes`
  # attr) the client-side guard in the upload hook.
  @logo_max_bytes 2_000_000

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, dgettext("dashboard_admin", "Admin"))
     |> assign(:profile, nil)
     |> assign(:pending_action, nil)
     |> assign(:role_change_submitting, false)
     |> assign(:invite_form, UserActions.invite_form())
     |> assign(:accent_draft, nil)
     |> assign(:setting_errors, %{})
     |> assign(:setting_drafts, %{})
     |> assign(:max_logo_bytes, @logo_max_bytes)
     |> allow_upload(:email_logo,
       accept: ~w(.png),
       max_entries: 1,
       max_file_size: @logo_max_bytes,
       auto_upload: true,
       progress: &handle_logo_progress/3
     )}
  end

  @impl Phoenix.LiveView
  def handle_params(_params, _url, socket) do
    {:noreply, load_data(socket)}
  end

  # --- Settings tab events ---

  @impl Phoenix.LiveView
  def handle_event("set_setting", %{"key" => key, "enabled" => state}, socket) do
    with {:ok, atom_key} <- parse_setting_key(key),
         :boolean <- Formatters.kind(atom_key),
         {:ok, parsed} <- parse_setting_value(state) do
      handle_setting_update(socket, atom_key, parsed)
    else
      _other ->
        {:noreply,
         put_flash(socket, :error, dgettext("dashboard_admin", "Could not update setting."))}
    end
  end

  # Submit handler used by score and email inputs that don't fit the
  # two-state Enabled/Disabled toggle pattern. Score inputs autosave on blur
  # via `phx-change`, so the handler short-circuits when the value is
  # unchanged to avoid spurious flashes on tab-through.
  def handle_event("save_setting", %{"key" => key} = params, socket) do
    raw_value = Map.get(params, "value", "")

    with {:ok, atom_key} <- parse_setting_key(key),
         {:ok, value} <- parse_typed_value(atom_key, raw_value),
         :changed <- detect_change(socket, atom_key, value) do
      handle_typed_setting_update(socket, atom_key, value)
    else
      # Submitting the value already in effect (e.g. a built-in default the
      # field was pre-populated with) is a legitimate no-op, not an error -
      # acknowledge it with the same saved pulse a real write gets so the
      # button doesn't look like it did nothing.
      :unchanged ->
        {:noreply, push_event(socket, "ts:setting-saved", %{key: key})}

      :invalid ->
        {:noreply, put_setting_error(socket, key, value_invalid_message(key), raw_value)}

      _other ->
        {:noreply,
         put_flash(socket, :error, dgettext("dashboard_admin", "Could not update setting."))}
    end
  end

  # The locale buttons carry their choice in `phx-value-locale` rather than a
  # form field, but everything downstream - the supported-set check, change
  # detection, the flash, the error path - is identical to a typed setting
  # save, so this reshapes the params and delegates rather than growing a
  # second copy of that pipeline. An empty string clears the override, exactly
  # as the blank option did.
  def handle_event("set_locale", %{"key" => key, "locale" => locale}, socket) do
    handle_event("save_setting", %{"key" => key, "value" => locale}, socket)
  end

  # The choice rows' segmented control and "Use default" button, reshaped and
  # delegated like `set_locale`. Their param is `choice` because a button's
  # native `value` property would overwrite a `phx-value-value` with "".
  def handle_event("set_choice", %{"key" => key, "choice" => choice}, socket) do
    {:noreply, socket} = handle_event("save_setting", %{"key" => key, "value" => choice}, socket)
    {:noreply, focus_after_reset(socket, key, choice)}
  end

  # The accent picker is preview-only: picking a colour never writes to
  # `AppSettings` directly. It only updates `accent_draft`, which the hex
  # field mirrors, so the hex form's submit remains the single writer for
  # `email_brand_accent` - see the comment on `Settings.brand_accent_row/1`.
  def handle_event("preview_accent", %{"choice" => value}, socket) do
    case Branding.normalise_accent(value) do
      nil -> {:noreply, socket}
      hex -> {:noreply, assign(socket, :accent_draft, hex)}
    end
  end

  # --- Email branding: logo upload ---

  # Required by the upload form's phx-change. The work happens in
  # `handle_logo_progress/3` once the auto-upload completes; this only needs
  # to re-render so validation errors reach the page.
  def handle_event("validate_email_logo", _params, socket), do: {:noreply, socket}

  # Pushed by the upload hook when the browser cannot decode the file the
  # admin picked — a corrupt PNG, or an SVG that references resources the
  # canvas render cannot resolve. Nothing was uploaded, so this only reports.
  def handle_event("email_logo_conversion_failed", _params, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       dgettext("dashboard_admin", "That image could not be read. Try a PNG or JPEG.")
     )}
  end

  # Pushed by the upload hook when the picked source file is too large to be
  # worth rasterising at all. Rejected before `readAsDataURL`, so nothing was
  # read or uploaded.
  def handle_event("email_logo_too_large", _params, socket) do
    {:noreply, put_flash(socket, :error, logo_too_large_message())}
  end

  def handle_event("remove_email_logo", _params, socket) do
    case Branding.remove_logo() do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, dgettext("dashboard_admin", "Email logo removed."))
         |> load_data()}

      {:error, reason} ->
        Logger.warning("Failed to remove email logo", reason: LogFormat.reason(reason))

        {:noreply,
         put_flash(socket, :error, dgettext("dashboard_admin", "Could not remove the logo."))}
    end
  end

  # --- Users tab events (see TymeslotWeb.AdminLive.UserActions) ---

  def handle_event("request_promote", params, socket),
    do: UserActions.open_pending_action(:promote, params, socket)

  def handle_event("request_demote", params, socket),
    do: UserActions.open_pending_action(:demote, params, socket)

  def handle_event("cancel_pending_action", _params, socket),
    do: {:noreply, UserActions.clear_pending_action(socket)}

  def handle_event("promote_user", %{"id" => id}, socket), do: UserActions.promote(id, socket)

  def handle_event("demote_user", %{"id" => id}, socket), do: UserActions.demote(id, socket)

  def handle_event("request_delete", params, socket),
    do: UserActions.open_pending_action(:delete, params, socket)

  def handle_event("delete_user", %{"id" => id}, socket), do: UserActions.delete(id, socket)

  def handle_event("invite_user", %{"invite" => %{"email" => email}}, socket)
      when is_binary(email),
      do: UserActions.invite(email, socket)

  def handle_event("resend_invitation", %{"id" => id}, socket),
    do: UserActions.resend_invitation(id, socket)

  def handle_event("request_cancel_invitation", params, socket),
    do: UserActions.open_pending_action(:cancel_invitation, params, socket)

  def handle_event("cancel_invitation", %{"id" => id}, socket),
    do: UserActions.cancel_invitation(id, socket)

  # --- Email branding helpers ---

  # Auto-upload progress callback. Consumes the entry only once it is fully
  # uploaded; `consume_uploaded_entry/3` also releases the temporary file, so
  # a rejected PNG leaves nothing behind.
  defp handle_logo_progress(:email_logo, entry, socket) do
    if entry.done? do
      {:noreply, store_uploaded_logo(socket, entry)}
    else
      {:noreply, socket}
    end
  end

  defp store_uploaded_logo(socket, entry) do
    result =
      consume_uploaded_entry(socket, entry, fn %{path: path} ->
        {:ok, Branding.store_logo(path)}
      end)

    case result do
      {:ok, _relative} ->
        socket
        |> put_flash(:info, dgettext("dashboard_admin", "Email logo updated."))
        |> load_data()

      {:error, :not_a_png} ->
        put_flash(
          socket,
          :error,
          dgettext("dashboard_admin", "That file is not a valid image and was not saved.")
        )

      {:error, reason} ->
        Logger.warning("Failed to store email logo", reason: LogFormat.reason(reason))
        put_flash(socket, :error, dgettext("dashboard_admin", "Could not save the logo."))
    end
  end

  defp handle_setting_update(socket, atom_key, parsed) do
    case AppSettings.update(%{atom_key => parsed}) do
      {:ok, _settings} ->
        {:noreply,
         socket
         |> put_flash(:info, Formatters.toggled(atom_key, parsed))
         |> load_data()}

      {:error, :would_lock_out} ->
        {:noreply, put_flash(socket, :error, lock_out_message(atom_key, parsed))}

      {:error, {:pinned, _key, env_var}} ->
        {:noreply, put_flash(socket, :error, Formatters.pinned_reason(env_var))}

      {:error, _changeset} ->
        {:noreply,
         put_flash(socket, :error, dgettext("dashboard_admin", "Could not update setting."))}
    end
  end

  # Picks the lock-reason copy that matches the specific key/value the admin
  # tried to set. Falls back to a generic message if no tailored clause
  # exists, so an SSO toggle rejection never shows a password-auth message.
  defp lock_out_message(key, value) do
    Formatters.lock_reason(key, value) ||
      dgettext("dashboard_admin", "That change would lock everyone out and was not applied.")
  end

  # --- Settings helpers ---

  defp parse_setting_key(key) do
    AppSettings.keys()
    |> Map.new(fn k -> {Atom.to_string(k), k} end)
    |> Map.fetch(key)
  end

  defp parse_setting_value("true"), do: {:ok, true}
  defp parse_setting_value("false"), do: {:ok, false}
  defp parse_setting_value(_other), do: :error

  defp handle_typed_setting_update(socket, key, value) do
    case AppSettings.update(%{key => value}) do
      {:ok, _settings} ->
        {:noreply,
         socket
         |> update(:setting_errors, &Map.delete(&1, Atom.to_string(key)))
         |> update(:setting_drafts, &Map.delete(&1, Atom.to_string(key)))
         |> put_flash(
           :info,
           dgettext("dashboard_admin", "%{name} updated.", name: Formatters.humanise(key))
         )
         |> push_event("ts:setting-saved", %{key: Atom.to_string(key)})
         |> load_data()}

      {:error, {:pinned, _key, env_var}} ->
        {:noreply, put_flash(socket, :error, Formatters.pinned_reason(env_var))}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         put_setting_error(socket, Atom.to_string(key), changeset_message(changeset, key), value)}

      {:error, _other} ->
        {:noreply,
         put_flash(socket, :error, dgettext("dashboard_admin", "Could not update setting."))}
    end
  end

  defp parse_typed_value(key, raw) do
    case Formatters.kind(key) do
      :score -> parse_score(raw)
      :email -> parse_email(raw)
      :colour -> parse_colour(raw)
      :text -> parse_text(raw)
      :locale -> parse_locale(key, raw)
      :choice -> parse_choice(key, raw)
      kind when kind in [:boolean, :logo, :none] -> :invalid
    end
  end

  defp detect_change(socket, key, value) do
    case get_in(socket.assigns, [:effective_values, key]) do
      nil -> :changed
      entry -> if current_value(key, entry) == value, do: :unchanged, else: :changed
    end
  end

  # A choice control always shows a value chosen, the computed default
  # included, so clicking the option already shown must still store it: the
  # comparison is with what is stored. Every other row compares with the
  # value it shows.
  defp current_value(key, entry) do
    if Formatters.kind(key) == :choice, do: entry.db_value, else: entry.value
  end

  # "Use default" removes itself once the override is cleared, which would
  # drop keyboard focus on the page; move it to the option now chosen.
  defp focus_after_reset(socket, key, "") do
    with {:ok, atom_key} <- parse_setting_key(key),
         %{db_value: nil} <- socket.assigns.effective_values[atom_key] do
      push_event(socket, "ts:focus-chosen", %{id: "admin-setting-#{key}"})
    else
      _other -> socket
    end
  end

  defp focus_after_reset(socket, _key, _choice), do: socket

  # Empty string clears the override. Trim to avoid whitespace-only inputs
  # reaching the schema.
  defp parse_email(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      trimmed -> {:ok, trimmed}
    end
  end

  defp parse_email(_other), do: :invalid

  defp parse_score(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {score, ""} when score >= 0.0 and score <= 1.0 -> {:ok, score}
      _other -> :invalid
    end
  end

  defp parse_score(_other), do: :invalid

  # Normalised here as well as in the changeset so `detect_change/3` compares
  # like with like: the native colour picker submits "#14B8A6" where the row
  # holds "#14b8a6", and an unnormalised comparison would read as a change and
  # flash "updated" on every tab-through.
  defp parse_colour(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      trimmed -> normalised_colour(trimmed)
    end
  end

  defp parse_colour(_other), do: :invalid

  defp normalised_colour(value) do
    case Branding.normalise_accent(value) do
      nil -> :invalid
      hex -> {:ok, hex}
    end
  end

  # The supported set is configuration, so an unrecognised code is rejected
  # here as well as in the changeset: the buttons can only offer valid codes
  # for the setting's own tier, which makes anything else a hand-crafted
  # submission.
  defp parse_locale(key, value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        {:ok, nil}

      code ->
        if code in Locales.supported_codes(Locales.surface_for_setting(key)),
          do: {:ok, code},
          else: :invalid
    end
  end

  defp parse_locale(_key, _other), do: :invalid

  # Only the listed values, so a hand-crafted submission cannot reach the
  # changeset. An empty string clears the override (the "Use default" button).
  defp parse_choice(_key, ""), do: {:ok, nil}

  defp parse_choice(key, value) when is_binary(value) do
    if Enum.any?(Formatters.choices(key), fn {listed, _label} -> listed == value end),
      do: {:ok, value},
      else: :invalid
  end

  defp parse_choice(_key, _other), do: :invalid

  defp parse_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      trimmed -> {:ok, trimmed}
    end
  end

  defp parse_text(_other), do: :invalid

  defp value_invalid_message(key) do
    case parse_setting_key(key) do
      {:ok, atom_key} ->
        case Formatters.kind(atom_key) do
          :score -> dgettext("dashboard_admin", "Enter a number between 0.0 and 1.0.")
          :email -> dgettext("dashboard_admin", "Enter a valid email address.")
          :colour -> dgettext("dashboard_admin", "Enter a hex colour such as #14b8a6.")
          :text -> dgettext("dashboard_admin", "That value is too long.")
          :locale -> dgettext("dashboard_admin", "Choose one of the supported languages.")
          :choice -> dgettext("dashboard_admin", "Choose one of the options shown.")
          _other -> dgettext("dashboard_admin", "Could not update setting.")
        end

      _other ->
        dgettext("dashboard_admin", "Could not update setting.")
    end
  end

  # The refused value stays in the field beside its error.
  defp put_setting_error(socket, key, message, value) do
    socket
    |> update(:setting_errors, &Map.put(&1, key, message))
    |> update(:setting_drafts, &Map.put(&1, key, to_string(value)))
  end

  # Changeset errors from validate_format ("has invalid format") and
  # validate_number ("must be greater than or equal to 0.0", etc.) are
  # accurate but not friendly. Map them to the same human messages the inline
  # parser uses so admins see one consistent phrasing whichever guard catches
  # the bad input.
  defp changeset_message(%Ecto.Changeset{errors: errors}, key) do
    case Keyword.get(errors, key) do
      {_message, _meta} -> value_invalid_message(Atom.to_string(key))
      nil -> dgettext("dashboard_admin", "Could not update setting.")
    end
  end

  # --- Data loading ---

  defp load_data(socket) do
    user = socket.assigns.current_user
    profile = Profiles.get_profile(user.id) || %ProfileSchema{user_id: user.id}
    effective_values = AppSettings.effective_values()
    accent = Map.fetch!(effective_values, :email_brand_accent).value

    socket
    |> assign(:profile, profile)
    |> assign(:effective_values, effective_values)
    |> assign(:email_logo_url, Branding.logo_url())
    |> assign(:stock_accent, Branding.stock_accent())
    |> assign(:accent_preview, Branding.accent_preview(accent))
    |> assign(:accent_draft, nil)
    |> assign(:users, AdminRoles.list_users())
    |> assign(:user_count, AdminRoles.count_users())
    |> assign(:admin_count, AdminRoles.count_admins())
    |> assign(:self_demote_blocked?, not AdminRoles.remaining_signin_capable_admins?(user))
    |> assign(:invitations_available?, Invitations.available?())
  end

  # Config-level errors (`:too_many_files`) come from `upload_errors/1`; a
  # rejected entry (`:too_large`, `:not_accepted`, or a disk-level
  # `{:writer_failure, reason}`) only shows up per-entry via `upload_errors/2`
  # - without iterating entries those never reach the admin at all.
  defp logo_error_messages(upload) do
    config_errors = upload |> upload_errors() |> Enum.map(&upload_error_message/1)

    entry_errors =
      upload.entries
      |> Enum.flat_map(&upload_errors(upload, &1))
      |> Enum.map(&upload_error_message/1)

    config_errors ++ entry_errors
  end

  defp upload_error_message(:too_large), do: logo_too_large_message()

  defp upload_error_message(:not_accepted),
    do: dgettext("dashboard_admin", "That file type is not supported.")

  defp upload_error_message(:too_many_files),
    do: dgettext("dashboard_admin", "Upload one logo at a time.")

  defp upload_error_message(_other),
    do: dgettext("dashboard_admin", "The logo could not be uploaded.")

  # Shared by the framework-level `:too_large` upload error and the hook's
  # client-side pre-check, so both phrase the limit identically and neither
  # hardcodes it - `@logo_max_bytes` is the only place the number lives.
  defp logo_too_large_message do
    dgettext(
      "dashboard_admin",
      "That image is too large. Pick one under %{limit}.",
      limit: logo_max_size_label()
    )
  end

  defp logo_max_size_label, do: "#{div(@logo_max_bytes, 1_000_000)} MB"

  # The support card asks for alert reports only once alerts can actually
  # reach someone: switched on, with a recipient to send them to.
  defp alerts_ready?(effective_values) do
    Map.fetch!(effective_values, :admin_alerts_enabled).value == true and
      Map.fetch!(effective_values, :admin_alert_email).value not in [nil, ""]
  end

  # --- Render: each tab is a thin shell around its component module ---

  @impl Phoenix.LiveView
  def render(%{live_action: :users} = assigns) do
    ~H"""
    <Layout.admin_layout
      live_action={@live_action}
      current_user={@current_user}
      profile={@profile}
      alerts_ready={alerts_ready?(@effective_values)}
    >
      <Users.users_tab
        users={@users}
        current_user={@current_user}
        user_count={@user_count}
        admin_count={@admin_count}
        self_demote_blocked?={@self_demote_blocked?}
        pending_action={@pending_action}
        role_change_submitting={@role_change_submitting}
        invite_form={@invite_form}
        invitations_available?={@invitations_available?}
      />
    </Layout.admin_layout>
    """
  end

  # Every other live_action is a settings tab. The router only routes the ones
  # `Tabs` declares, so there is no unknown-tab case to guard here.
  def render(assigns) do
    ~H"""
    <Layout.admin_layout
      live_action={@live_action}
      current_user={@current_user}
      profile={@profile}
      alerts_ready={alerts_ready?(@effective_values)}
    >
      <Settings.settings_tab
        tab={@live_action}
        effective_values={@effective_values}
        email_logo_url={@email_logo_url}
        upload={@uploads.email_logo}
        logo_errors={logo_error_messages(@uploads.email_logo)}
        stock_accent={@stock_accent}
        accent_preview={@accent_preview}
        accent_draft={@accent_draft}
        setting_errors={@setting_errors}
        setting_drafts={@setting_drafts}
        max_logo_bytes={@max_logo_bytes}
      />
    </Layout.admin_layout>
    """
  end
end
