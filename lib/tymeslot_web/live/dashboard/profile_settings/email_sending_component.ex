defmodule TymeslotWeb.Dashboard.ProfileSettings.EmailSendingComponent do
  @moduledoc """
  Manages the authenticated owner's tested sending identity: an SMTP server,
  or a Microsoft account where the instance offers it.

  Initial settings are loaded by the connected dashboard. Later actions use
  owner-scoped domain APIs and the version held on the server. Credentials
  survive only in a short-lived test task, never in socket assigns or HTML.
  A successful test activates its saved revision only while setup remains on.
  Every outcome (a test result, switching off, a deletion, an error) is
  announced once through a toast; inline copy is not a live region.
  New identities start with the profile name and an editable email-username
  suggestion for the public From address; saved identities stay authoritative.
  Closing setup cancels the pending operation and returns sending to the platform.
  The first switch-on asks the owner to acknowledge how custom sending works;
  setup opens only once that acknowledgement is stored.

  Saving and switching on need a recent sign-in (see `Tymeslot.EmailSending`):
  the browser's session token goes to the domain with each, and a refusal
  opens `ConfirmIdentityComponent`. Setup opens only after a recent sign-in:
  without one, switching on opens the dialog instead and the owner switches
  on again once confirmed, so a passwordless owner, who confirms by signing
  in again and leaves the page, does so before typing anything.

  A Microsoft account is connected on Microsoft's own page: the component only
  sends the owner there, and `OAuthCallbackHandler` brings them back with the
  account saved and switched on, or with the reason it was not. Either method
  replaces the other, so the picker chooses what to set up next and changes
  nothing by itself.

  An owner who may not send from their own server (their plan or the instance
  does not offer it) but still has a saved identity sees only what the domain
  allows them without access: switching that identity off and deleting it.
  Without a saved identity they see nothing.
  """

  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Microsoft, Settings}
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Profiles
  alias TymeslotWeb.Components.Dashboard.ConfirmIdentityComponent

  alias TymeslotWeb.Dashboard.ProfileSettings.EmailSending.{
    ErrorMessages,
    FormInput,
    Outcomes,
    View
  }

  alias TymeslotWeb.Helpers.FormErrors
  alias TymeslotWeb.Hooks.ModalHook

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     socket
     |> ModalHook.mount_modal(custom_sender_acknowledgement: false, delete_custom_sender: false)
     |> assign(
       current_user: nil,
       session_token: nil,
       profile: nil,
       initialized_owner_id: nil,
       settings_loaded: false,
       available: false,
       microsoft_offered: false,
       method: :smtp,
       settings: nil,
       form_values: FormInput.values(nil),
       from_address_edited: false,
       form_errors: %{},
       form_generation: 0,
       custom_smtp_open: false,
       pending: nil,
       notice: nil,
       error_message: nil
     )}
  end

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    socket =
      socket
      |> reset_changed_owner(assigns)
      |> assign(Map.take(assigns, [:id, :current_user, :session_token, :profile]))
      |> initialize(assigns)

    {:ok, socket}
  end

  defp reset_changed_owner(socket, assigns) do
    incoming_owner = user_id(Map.get(assigns, :current_user, socket.assigns.current_user))

    if socket.assigns.initialized_owner_id &&
         incoming_owner != socket.assigns.initialized_owner_id do
      socket
      |> cancel_pending()
      |> apply_settings(nil)
      |> close_acknowledgement()
      |> assign(initialized_owner_id: nil, settings_loaded: false, available: false)
    else
      socket
    end
  end

  # The parent's initial DTO is intentionally consumed once per owner. Flash
  # updates can carry that old snapshot after a local save; reapplying it would
  # resurrect a stale version and overwrite unsaved form edits. Availability
  # arrives with it and is then kept current here (see `with_ready/3`).
  defp initialize(socket, %{smtp_settings_loaded: true, smtp_settings: settings} = assigns) do
    case socket.assigns.current_user do
      %UserSchema{id: owner_id} when owner_id != socket.assigns.initialized_owner_id ->
        socket
        |> cancel_pending()
        |> assign(
          initialized_owner_id: owner_id,
          settings_loaded: true,
          available: Map.get(assigns, :available, false) == true,
          microsoft_offered: Microsoft.offered?()
        )
        |> apply_settings(settings)

      _initialized_or_anonymous ->
        socket
    end
  end

  defp initialize(socket, _assigns), do: socket

  @impl Phoenix.LiveComponent
  def handle_event("toggle_custom_smtp", _params, %{assigns: %{custom_smtp_open: true}} = socket),
    do: with_ready(socket, &switch_off/1, allow_pending: true, owner_only: true)

  def handle_event("toggle_custom_smtp", _params, socket),
    do: with_ready(socket, &switch_on/1, allow_pending: true, allow_closed: true, recheck: true)

  def handle_event("disable_smtp", _params, socket),
    do: with_ready(socket, &switch_off_enabled/1, owner_only: true)

  def handle_event("choose_sending_method", %{"method" => method}, socket),
    do: with_ready(socket, &choose_method(&1, method), [])

  def handle_event("connect_microsoft", _params, socket),
    do: with_ready(socket, &connect_microsoft/1, recheck: true)

  # The checkbox carries no value; the server holds whether it is ticked.
  def handle_event("custom_sending_acknowledgement_change", _params, socket) do
    with_acknowledgement_open(socket, fn socket ->
      ModalHook.show_modal(socket, :custom_sender_acknowledgement, %{
        understood: not understood?(socket)
      })
    end)
  end

  def handle_event("continue_custom_sending", _params, socket) do
    with_acknowledgement_open(socket, fn socket ->
      if understood?(socket), do: acknowledge(socket), else: socket
    end)
  end

  def handle_event("cancel_custom_sending_acknowledgement", _params, socket),
    do: with_acknowledgement_open(socket, &cancel_acknowledgement/1, allow_pending: true)

  # Validation runs on every keystroke, so its failures stay inline, unannounced.
  def handle_event("validate_smtp", %{"smtp" => params} = event, socket),
    do: with_ready(socket, &validate(&1, params, event["_target"]), quiet: true)

  def handle_event("test_and_save_smtp", %{"smtp" => params}, socket) do
    with_ready(
      socket,
      fn socket -> test_and_save(socket, form_attributes(socket, params, :submit)) end,
      recheck: true
    )
  end

  def handle_event("request_delete_smtp", _params, socket),
    do: with_ready(socket, &request_delete/1, owner_only: true)

  def handle_event("cancel_delete_smtp", _params, socket),
    do: with_ready(socket, &ModalHook.hide_modal(&1, :delete_custom_sender), owner_only: true)

  def handle_event("delete_smtp", _params, socket),
    do: with_ready(socket, &delete_settings/1, owner_only: true)

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp validate(socket, params, target) do
    socket =
      if target == ["smtp", "from_address"],
        do: assign(socket, :from_address_edited, true),
        else: socket

    attrs = form_attributes(socket, params, target)

    case EmailSending.change_settings(socket.assigns.current_user, attrs) do
      {:ok, changeset} ->
        errors =
          FormInput.clear_corrected(
            socket.assigns.form_errors,
            target,
            suggest_from_address?(socket)
          )

        assign(socket, form_values: FormInput.values(changeset), form_errors: errors)

      {:error, reason} ->
        failed(socket, reason, quiet: true)
    end
  end

  defp choose_method(%{assigns: %{microsoft_offered: true}} = socket, method)
       when method in ["microsoft", "smtp"] do
    method = if method == "microsoft", do: :microsoft, else: :smtp
    assign(socket, method: method, notice: nil, error_message: nil)
  end

  defp choose_method(socket, _unoffered), do: socket

  defp connect_microsoft(socket) do
    case Microsoft.start(socket.assigns.current_user, session_opts(socket)) do
      {:ok, url} -> redirect(socket, external: url)
      {:error, :not_acknowledged} -> not_acknowledged(socket)
      {:error, reason} -> failed(socket, reason)
    end
  end

  # Opening setup never activates an identity, and asks for the stored
  # acknowledgement first. Closing it cancels tests and returns active sending
  # to the platform through the existing version guard.
  @spec switch_on(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  defp switch_on(socket) do
    if EmailSending.acknowledged?(socket.assigns.current_user),
      do: open_setup(socket),
      else: open_acknowledgement(socket)
  end

  @spec switch_off(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  defp switch_off(socket) do
    socket = cancel_pending(socket)

    # Even a tab that opened an empty or disabled setup may now have an active
    # identity in another tab. Never hide that identity using an old snapshot.
    case EmailSending.get_settings(socket.assigns.current_user) do
      {:ok, %Settings{enabled: true} = current} ->
        if version(socket.assigns.settings) == Settings.version(current),
          do: disable_identity(socket),
          else: failed(socket, :stale)

      {:ok, settings} ->
        # A successful test may have saved this disabled revision while its
        # activation callback is still queued in another tab. Explicitly
        # disable it to invalidate that result before hiding setup.
        socket
        |> apply_settings(settings)
        |> disable_identity()

      {:error, :not_found} ->
        apply_settings(socket, nil)

      {:error, reason} ->
        failed(socket, reason)
    end
  end

  defp switch_off_enabled(%{assigns: %{settings: %Settings{enabled: true}}} = socket),
    do: switch_off(socket)

  defp switch_off_enabled(socket), do: socket

  # The modal holds the version it was opened for, so confirming deletes that
  # identity or nothing.
  defp request_delete(%{assigns: %{settings: %Settings{} = settings}} = socket),
    do: ModalHook.show_modal(socket, :delete_custom_sender, Settings.version(settings))

  defp request_delete(socket), do: socket

  defp open_setup(socket) do
    if ConfirmIdentityComponent.recent_or_request(socket) do
      socket
      |> apply_settings(socket.assigns.settings)
      |> assign(:custom_smtp_open, true)
    else
      socket
    end
  end

  defp open_acknowledgement(socket),
    do: ModalHook.show_modal(socket, :custom_sender_acknowledgement, %{understood: false})

  defp close_acknowledgement(socket),
    do: ModalHook.hide_modal(socket, :custom_sender_acknowledgement)

  defp understood?(socket),
    do: match?(%{understood: true}, socket.assigns.custom_sender_acknowledgement_modal_data)

  # Setup is already open when a test was refused for a missing
  # acknowledgement; then continuing only closes the modal.
  defp acknowledge(socket) do
    case EmailSending.acknowledge(socket.assigns.current_user) do
      {:ok, _user} ->
        socket = assign(close_acknowledgement(socket), :error_message, nil)
        if socket.assigns.custom_smtp_open, do: socket, else: open_setup(socket)

      {:error, reason} ->
        socket |> close_acknowledgement() |> failed(reason)
    end
  end

  # A test refused for a missing acknowledgement reopens the modal over open
  # setup; declining it there switches custom sending off as the switch would.
  defp cancel_acknowledgement(socket) do
    socket = close_acknowledgement(socket)
    if socket.assigns.custom_smtp_open, do: switch_off(socket), else: socket
  end

  # Modal events count only while the modal is open, so a forged event can
  # neither record an acknowledgement nor switch setup on or off.
  defp with_acknowledgement_open(socket, action, opts \\ []) do
    if socket.assigns.show_custom_sender_acknowledgement_modal,
      do: with_ready(socket, action, [allow_closed: true] ++ opts),
      else: {:noreply, socket}
  end

  # Availability is read once per owner and kept in assigns, so rendering and
  # validating on each keystroke cost no subscription lookup. `recheck: true`
  # reads it again first, for the steps towards sending: opening setup and
  # testing. Acknowledging and enabling are re-checked by the domain, whose
  # `:feature_disabled` refusal updates the assign through `failed/3`.
  #
  # `owner_only: true` marks what the domain allows an owner without access,
  # switching their identity off and deleting it, so it needs neither
  # availability nor open setup. The domain still scopes both to the owner
  # and to the version this page holds.
  defp with_ready(socket, action, opts) do
    socket = if Keyword.get(opts, :recheck, false), do: recheck_access(socket), else: socket
    owner_only = Keyword.get(opts, :owner_only, false)

    cond do
      not socket.assigns.settings_loaded or not (owner_only or socket.assigns.available) ->
        {:noreply,
         socket
         |> cancel_pending()
         |> failed(:feature_disabled, Keyword.take(opts, [:quiet]))}

      not (owner_only or socket.assigns.custom_smtp_open or
               Keyword.get(opts, :allow_closed, false)) ->
        {:noreply, socket}

      socket.assigns.pending && not Keyword.get(opts, :allow_pending, false) ->
        {:noreply, socket}

      true ->
        {:noreply, action.(socket)}
    end
  end

  defp recheck_access(socket) do
    assign(socket,
      available: EmailSending.available?(user_id(socket.assigns.current_user)),
      microsoft_offered: Microsoft.offered?()
    )
  end

  defp user_id(%UserSchema{id: id}), do: id
  defp user_id(_user), do: nil

  # Only a fresh identity owns defaults. Remembering whether From was edited
  # needs one boolean, rather than retaining or comparing SMTP credentials.
  @spec form_attributes(Phoenix.LiveView.Socket.t(), term(), term()) :: map()
  defp form_attributes(socket, params, target) do
    attrs = FormInput.attributes(params)

    if suggest_from_address?(socket) and
         (target == ["smtp", "username"] or
            (target == :submit and attrs["from_address"] in [nil, ""])) do
      FormInput.default_from_address(attrs)
    else
      attrs
    end
  end

  defp suggest_from_address?(socket),
    do:
      is_nil(FormInput.smtp_settings(socket.assigns.settings)) and
        not socket.assigns.from_address_edited

  defp test_and_save(socket, attrs) do
    user = socket.assigns.current_user

    case EmailSending.change_settings(user, attrs) do
      {:ok, %Changeset{valid?: true} = changeset} ->
        key = {:smtp_test, make_ref()}
        version = version(socket.assigns.settings)

        socket
        |> ModalHook.hide_modal(:delete_custom_sender)
        |> assign(
          form_values: FormInput.values(changeset),
          form_errors: %{},
          form_generation: socket.assigns.form_generation + 1,
          pending: %{key: key, owner_id: user.id},
          notice: nil,
          error_message: nil
        )
        |> start_async(
          key,
          Tasks.with_context(fn -> test_safely(user, attrs, version, session_opts(socket)) end)
        )

      {:ok, changeset} ->
        invalid_form(socket, changeset)

      {:error, reason} ->
        failed(socket, reason)
    end
  end

  # A task crash report must not inspect arguments containing submitted SMTP
  # credentials. The domain returns safe outcomes; unexpected failures become
  # one fixed category before Phoenix observes the task result.
  defp test_safely(user, attrs, version, opts) do
    EmailSending.test_and_save_settings(user, attrs, version, opts)
  rescue
    _error ->
      Logger.warning("SMTP settings test failed unexpectedly")
      {:error, :unexpected_failure}
  catch
    _kind, _reason ->
      Logger.warning("SMTP settings test terminated unexpectedly")
      {:error, :unexpected_failure}
  end

  @impl Phoenix.LiveComponent
  def handle_async({:smtp_test, _reference} = key, result, socket) do
    case socket.assigns.pending do
      %{key: ^key, owner_id: owner_id} when owner_id == socket.assigns.current_user.id ->
        socket = assign(socket, :pending, nil)

        # Activation re-checks availability in the domain.
        if socket.assigns.custom_smtp_open,
          do: {:noreply, test_result(socket, result)},
          else: {:noreply, socket}

      _stale_or_cancelled ->
        {:noreply, socket}
    end
  end

  # Activate only after accepting the current task's result in this LiveView.
  # Task cancellation or switching off first prevents late activation, even if
  # the SMTP test has already saved a new, disabled identity. The version guard
  # also prevents reactivating a configuration another tab disabled or replaced.
  defp test_result(socket, {:ok, {:ok, %Settings{} = settings}}) do
    socket = apply_settings(socket, settings)

    case EmailSending.enable_settings(
           socket.assigns.current_user,
           Settings.version(settings),
           session_opts(socket)
         ) do
      {:ok, enabled} ->
        socket
        |> apply_settings(enabled)
        |> assign(:notice, Outcomes.tested())
        |> Flash.put_flash(
          :info,
          dgettext(
            "dashboard_email_sending",
            "SMTP connection healthy. Settings saved and active."
          )
        )

      {:error, reason} ->
        failed(socket, reason)
    end
  end

  defp test_result(socket, {:ok, {:error, %Changeset{} = changeset}}),
    do: invalid_form(socket, changeset)

  defp test_result(socket, {:ok, {:error, :not_acknowledged}}), do: not_acknowledged(socket)

  defp test_result(socket, {:ok, {:error, reason}}), do: failed(socket, reason)
  defp test_result(socket, _unexpected), do: failed(socket, :unexpected_failure)

  defp not_acknowledged(socket),
    do: socket |> failed(:not_acknowledged) |> open_acknowledgement()

  defp disable_identity(socket) do
    socket = cancel_pending(socket)

    case EmailSending.disable_settings(
           socket.assigns.current_user,
           Settings.version(socket.assigns.settings)
         ) do
      {:ok, settings} ->
        socket
        |> apply_settings(settings)
        |> assign(:custom_smtp_open, false)
        |> Flash.put_flash(:info, Outcomes.switched_off(settings, socket.assigns.available))

      {:error, reason} ->
        failed(socket, reason)
    end
  end

  defp delete_settings(%{assigns: %{delete_custom_sender_modal_data: {_id, _revision}}} = socket) do
    version = socket.assigns.delete_custom_sender_modal_data
    deleted = socket.assigns.settings

    case EmailSending.delete_settings(socket.assigns.current_user, version) do
      :ok ->
        socket
        |> apply_settings(nil)
        |> focus_after_delete()
        |> Flash.put_flash(:info, Outcomes.deleted(deleted))

      {:error, reason} ->
        failed(socket, reason)
    end
  end

  defp delete_settings(socket), do: socket

  # The delete button that held focus is gone; move it to the switch. Without
  # access the whole section goes with it, and the toast is what remains.
  defp focus_after_delete(%{assigns: %{available: true}} = socket),
    do: push_event(socket, "focus", %{id: "use-custom-smtp"})

  defp focus_after_delete(socket), do: socket

  defp cancel_pending(%{assigns: %{pending: %{key: key}}} = socket) do
    socket |> cancel_async(key) |> assign(:pending, nil)
  end

  defp cancel_pending(socket), do: socket

  defp reload_settings(socket) do
    case EmailSending.get_settings(socket.assigns.current_user) do
      {:ok, settings} ->
        apply_settings(socket, settings)

      {:error, :not_found} ->
        apply_settings(socket, nil)

      # The caller, failed/3, reports the original failure.
      {:error, _reason} ->
        socket
    end
  end

  defp apply_settings(socket, settings) do
    smtp_settings = FormInput.smtp_settings(settings)

    socket
    |> ModalHook.hide_modal(:delete_custom_sender)
    |> assign(
      settings: settings,
      method: method(settings, socket.assigns),
      custom_smtp_open:
        match?(%Settings{enabled: true}, settings) or
          (settings != nil and socket.assigns.custom_smtp_open),
      form_values: FormInput.values(smtp_settings, Profiles.display_name(socket.assigns.profile)),
      from_address_edited: smtp_settings != nil,
      form_errors: %{},
      form_generation: socket.assigns.form_generation + 1,
      notice: nil,
      error_message: nil
    )
  end

  # What setup shows: the saved identity's method, or without one the method
  # last chosen; only ever one the instance offers.
  defp method(_settings, %{microsoft_offered: false}), do: :smtp
  defp method(%Settings{method: method}, _assigns), do: method
  defp method(nil, %{method: chosen}), do: chosen

  # `quiet: true` keeps the error inline without a toast, for validation.
  defp failed(socket, reason, opts \\ []) do
    message = ErrorMessages.message(reason, socket.assigns.method)

    socket =
      cond do
        reason in [:stale, :invalid_version, :settings_changed, :not_found] ->
          reload_settings(socket)

        reason == :feature_disabled ->
          socket |> close_acknowledgement() |> assign(:available, false)

        reason == :method_unavailable ->
          assign(socket, microsoft_offered: false, method: :smtp)

        reason == :reauthentication_required ->
          ConfirmIdentityComponent.request()
          socket

        true ->
          socket
      end

    if Keyword.get(opts, :quiet, false),
      do: assign(socket, error_message: message, notice: nil),
      else: show_error(socket, message)
  end

  defp invalid_form(socket, changeset) do
    socket
    |> assign(
      form_values: FormInput.values(changeset),
      form_errors: FormErrors.to_map(changeset),
      form_generation: socket.assigns.form_generation + 1
    )
    |> show_error(ErrorMessages.message(:invalid_settings, :smtp))
  end

  # The toast announces the error; the inline copy stays for reference and
  # carries no live-region role, so a screen reader hears it once.
  defp show_error(socket, message) do
    socket
    |> assign(error_message: message, notice: nil)
    |> Flash.put_flash(:error, message)
  end

  defp session_opts(socket), do: [session_token: socket.assigns.session_token]

  defp version(nil), do: :new
  defp version(%Settings{} = settings), do: Settings.version(settings)

  @impl Phoenix.LiveComponent
  def render(assigns) do
    mode = View.mode(assigns)

    # Which reason the withdrawn card gives: the instance or the account.
    assigns =
      assign(assigns,
        mode: mode,
        instance_enabled: mode == :withdrawn and EmailSending.deployment_enabled?()
      )

    View.settings(assigns)
  end
end
