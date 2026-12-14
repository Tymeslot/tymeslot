# Credo configuration for the Tymeslot Core repository.
#
# This is the canonical config for the standalone Core repo: the custom checks
# live under dev_support/credo_checks/ and are loaded via `requires` below.
%{
  configs: [
    %{
      name: "default",
      files: %{
        included: [
          "lib/",
          "test/",
          "dev_support/"
        ],
        excluded: [~r"/_build/", ~r"/deps/", ~r"/node_modules/", ~r"/dev_support/credo_checks/"]
      },
      plugins: [],
      requires: [
        # Tag taxonomy must be loaded first so the check can call TagTaxonomy.all()
        "test/support/tag_taxonomy.ex",
        # Same: the check reads its template list from this module.
        "test/support/global_config_templates.ex",
        "dev_support/credo_checks/**/*.ex"
      ],
      strict: false,
      parse_timeout: 5000,
      color: true,
      checks: %{
        enabled: [
          #
          ## Consistency Checks
          #
          {Credo.Check.Consistency.ExceptionNames, []},
          {Credo.Check.Consistency.ParameterPatternMatching, []},

          #
          ## Design Checks
          #
          {Credo.Check.Design.AliasUsage,
           [priority: :normal, if_nested_deeper_than: 1, if_called_more_often_than: 0]},
          {Credo.Check.Design.TagFIXME, []},
          {Credo.Check.Design.TagTODO, [exit_status: 2]},
          # Whole-project and the slowest single check; scoped to production
          # code, where a duplicated body is a drift risk rather than a
          # readable arrange/act/assert block, which halves its cost.
          {Credo.Check.Design.DuplicatedCode,
           [nodes_threshold: 2, mass_threshold: 40, files: %{excluded: ["test/"]}]},

          #
          ## Readability Checks
          #
          {Credo.Check.Readability.AliasOrder, []},
          {Credo.Check.Readability.FunctionNames, []},
          {Credo.Check.Readability.LargeNumbers, []},
          {Credo.Check.Readability.MaxLineLength, [priority: :low, max_length: 120]},
          {Credo.Check.Readability.ModuleAttributeNames, []},
          {Credo.Check.Readability.ModuleDoc, []},
          {Credo.Check.Readability.ModuleNames, []},
          {Credo.Check.Readability.ParenthesesInCondition, []},
          {Credo.Check.Readability.ParenthesesOnZeroArityDefs, []},
          {Credo.Check.Readability.PipeIntoAnonymousFunctions, []},
          {Credo.Check.Readability.PredicateFunctionNames, []},
          {Credo.Check.Readability.PreferImplicitTry, []},
          {Credo.Check.Readability.StringSigils, []},
          {Credo.Check.Readability.UnnecessaryAliasExpansion, []},
          {Credo.Check.Readability.VariableNames, []},
          {Credo.Check.Readability.WithSingleClause, []},
          {Credo.Check.Readability.SeparateAliasRequire, []},

          #
          ## Refactoring Opportunities
          #
          {Credo.Check.Refactor.Apply, []},
          {Credo.Check.Refactor.CondStatements, []},
          {Credo.Check.Refactor.CyclomaticComplexity, [max_complexity: 15]},
          {Credo.Check.Refactor.FilterCount, []},
          {Credo.Check.Refactor.FilterFilter, []},
          {Credo.Check.Refactor.FunctionArity, []},
          {Credo.Check.Refactor.LongQuoteBlocks, []},
          {Credo.Check.Refactor.MapJoin, []},
          {Credo.Check.Refactor.MatchInCondition, []},
          {Credo.Check.Refactor.NegatedConditionsInUnless, []},
          {Credo.Check.Refactor.NegatedConditionsWithElse, []},
          {Credo.Check.Refactor.Nesting, [max_nesting: 4]},
          {Credo.Check.Refactor.RedundantWithClauseResult, []},
          {Credo.Check.Refactor.RejectReject, []},
          {Credo.Check.Refactor.UnlessWithElse, []},
          {Credo.Check.Refactor.WithClauses, []},

          #
          ## Custom Project Checks (low priority, only visible with --strict)
          #
          {CredoChecks.ThinWrapperFunctions, [priority: :low]},
          {CredoChecks.EmptyFiles, [priority: :low]},
          {CredoChecks.LargeModules, [priority: :low, max_lines: 650, hard_max_lines: 750]},
          # Suggest ~p/url(~p) in appropriate contexts (conservative by default)
          {CredoChecks.Phoenix.UsePSigil, [priority: :low, mode: :moderate, ignore_tests?: true]},
          {CredoChecks.UseCoreInputs, []},
          {CredoChecks.NoNativePickers, []},
          {CredoChecks.NoBrowserValidation,
           [
             # These integration forms keep the browser's validation: their name
             # and API key have no inline error to fall back on (see
             # server_url_attrs/0 in integrations/shared/ui_components.ex).
             allowed_files: [
               "components/dashboard/integrations/calendar/caldav_reconnect_modal.ex",
               "components/dashboard/integrations/calendar/exchange_config.ex",
               "components/dashboard/integrations/calendar/ics_url_config.ex",
               "components/dashboard/integrations/calendar/shared_form_components.ex",
               "components/dashboard/integrations/video/custom_config.ex",
               "components/dashboard/integrations/video/edit_video_integration_modal.ex",
               "components/dashboard/integrations/video/jitsi_config.ex",
               "components/dashboard/integrations/video/kmeet_config.ex",
               "components/dashboard/integrations/video/mirotalk_config.ex",
               "components/dashboard/integrations/video/nextcloud_talk_config.ex"
             ]
           ]},
          {CredoChecks.UseCoreModal, []},
          {CredoChecks.NoNativeTitle, []},
          {CredoChecks.NoInlineSvg,
           [
             # Artwork, not icons: the icon renderer itself, the loading
             # spinner, a chart drawn from data, and generated avatar images.
             allowed_files: [
               "lib/tymeslot_web/components/core_components/icons.ex",
               "lib/tymeslot_web/components/core_components/feedback.ex",
               # The one remaining <svg> is inside a `<script nomodule>` JS string
               # (the "browser not supported" page), which cannot render a component.
               "lib/tymeslot_web/components/layouts.ex",
               "lib/tymeslot_web/live/dashboard/analytics_live/visits_chart.ex",
               "lib/tymeslot/profiles/avatars/fallback.ex"
             ]
           ]},
          {CredoChecks.UseModalHook, []},
          {CredoChecks.UseColorScale, [priority: :low]},
          {CredoChecks.NoArbitraryHexColors, [priority: :low]},
          {CredoChecks.RequireDashboardPage, [priority: :low]},
          {CredoChecks.Phoenix.RequireComponentAttrs, [priority: :high]},
          {CredoChecks.TestModuleTagRequired, [priority: :high]},
          {CredoChecks.TestGlobalConfigRequiresSync, [priority: :high]},
          {CredoChecks.AppEnvAccessor, [priority: :high]},
          # Logger hygiene: violations are :low while being cleared; raise to :high after Phase 3-4
          {CredoChecks.NoStringInterpolationInLogger, [priority: :high]},
          {CredoChecks.NoMapMetadataInLogger, [priority: :high]},
          {CredoChecks.NoInspectInLoggerMetadata, [priority: :high]},
          {CredoChecks.MigrationConstraintSafety, [priority: :high, enforce_after: "20260329"]},
          {CredoChecks.RepoCallBoundary, [priority: :normal]},
          {CredoChecks.WebLayerBoundary, [priority: :normal]},
          {CredoChecks.WorkerCallBoundary, [priority: :normal]},
          # Files that name the web layer on purpose:
          # - reserved_paths.ex: no username may shadow a static path, and the
          #   endpoint's own list is the only complete one.
          # - url_builder.ex and secret_key_base.ex: the domain's one way to the
          #   endpoint's address and to its secret.
          # - auth/session.ex: disconnects a signed-out session's live sockets
          #   through the endpoint's broadcast.
          # - security/captcha.ex and admin_alert_delivery/email_notifier.ex:
          #   read the endpoint's address directly; security/ takes nothing
          #   from utils/, so captcha.ex cannot go through UrlBuilder.
          {CredoChecks.DomainLayerBoundary,
           [
             priority: :normal,
             allowed: [
               "lib/tymeslot/profiles/reserved_paths.ex",
               "lib/tymeslot/utils/url_builder.ex",
               "lib/tymeslot/security/secret_key_base.ex",
               "lib/tymeslot/auth/session.ex",
               "lib/tymeslot/security/captcha.ex",
               "lib/tymeslot/admin_alert_delivery/email_notifier.ex"
             ]
           ]},
          {CredoChecks.RateLimiterBoundary, [priority: :normal]},
          {CredoChecks.ConnectionProbeBoundary, [priority: :normal]},
          {CredoChecks.ClockUsage,
           [
             priority: :normal,
             paths: [
               "/tymeslot/bookings/",
               "/tymeslot/availability/",
               "/tymeslot/security/",
               "/tymeslot/integrations/shared/oauth/",
               # No trailing slash: also covers the top-level context module
               # beside the directory, which `String.contains?` would miss.
               "/tymeslot/analytics",
               "/tymeslot/captcha",
               "/tymeslot/credential_reencryption",
               "/tymeslot/integrations/health_check",
               "/tymeslot/free_busy",
               "/tymeslot/timezones/",
               # The directory only: `calendar_grid.ex` itself still reads the
               # wall clock in code another branch is moving.
               "/tymeslot/calendar_grid/",
               "/tymeslot/integrations/calendar/events.ex"
             ]
           ]},
          {CredoChecks.GettextDomainBoundary, [priority: :high]},
          {CredoChecks.NoUnsafeSanitizeMerge, [priority: :normal]},
          # The three below mechanise rules that CLAUDE.md's prefer/avoid table
          # already states in prose. Ported from ex_slop and oeditus_credo
          # (both MIT) rather than taking the dependencies, so each is scoped
          # to this codebase's conventions and lives beside the other checks.
          #
          # The first run found 105 dual-key reads, 56 silent rescues and 8
          # boolean cases: a backlog worked through deliberately, rather than
          # fixed under a red gate. (NoSwallowedException's count dropped
          # from its original 116 once the heuristic learned that passing
          # the rescued exception on to a helper counts as handling it, not
          # swallowing it; the residual count was genuine silent rescues.)
          # All three have now reached zero and are gated.
          {CredoChecks.NoDualKeyAccess, [priority: :normal]},
          {CredoChecks.NoCaseOnBoolean, [priority: :low]},
          {CredoChecks.NoSwallowedException, [priority: :normal]},
          {CredoChecks.NoInlineCaldavList, [priority: :normal]},
          {CredoChecks.AttendeeNotificationsBoundary, []},
          {CredoChecks.ContextDirection, [priority: :normal]},
          # Infrastructure, security and utils name no domain context. The
          # allowlist holds the references that predate the check and only
          # shrinks: the check reports an entry its file no longer needs.
          {CredoChecks.FoundationLayerBoundary,
           [
             priority: :normal,
             allowed: [
               {"lib/tymeslot/infrastructure/error_tracking/oban_outcomes.ex", [Tymeslot.Jobs]},
               {"lib/tymeslot/security/account_standing.ex", [Tymeslot.Auth]},
               {"lib/tymeslot/security/account_totals.ex",
                [
                  Tymeslot.Integrations.Calendar,
                  Tymeslot.Integrations.Video,
                  Tymeslot.Invitations,
                  Tymeslot.MeetingTypes,
                  Tymeslot.Polls
                ]},
               {"lib/tymeslot/security/field_validators/integration_name_validator.ex",
                [Tymeslot.Validation]},
               {"lib/tymeslot/security/sending_budget/charged_recipient_schema.ex",
                [Tymeslot.Auth]},
               {"lib/tymeslot/security/sending_budget/refused_booking_schema.ex",
                [Tymeslot.Auth]},
               {"lib/tymeslot/security/sending_budget/refused_bookings.ex", [Tymeslot.Emails]}
             ]
           ]},
          # The block below mechanises rules that were previously enforced by
          # review alone. All are at zero findings and gated: they are
          # regression guards for failure modes this codebase has either
          # already paid for once or cannot detect at runtime, since every one
          # of them fails silently rather than raising.
          {CredoChecks.PhantomLiveCallback, [priority: :high]},
          {CredoChecks.PutFlashInLiveComponent, [priority: :normal]},
          # The Stripe client talks to one fixed host with its own Req.Test
          # stub, retry policy and timeouts; the wrapper's SSRF guard, body cap
          # and shared test stub are for user-supplied destinations.
          {CredoChecks.HttpClientBoundary,
           [priority: :normal, allowed: ["lib/tymeslot/integrations/stripe/client.ex"]]},
          {CredoChecks.ProviderResponseBoundary,
           [
             priority: :normal,
             allowed: ["lib/tymeslot/integrations/video/providers/nextcloud_talk/client.ex"]
           ]},
          {CredoChecks.TaskSpawnBoundary, [priority: :normal]},
          {CredoChecks.NoSaasReferenceInCore, [priority: :high]},
          {CredoChecks.NoMixEnvInCoreLib, [priority: :high]},
          {CredoChecks.PreloadOrderThroughAssociation, [priority: :normal]},
          {CredoChecks.ObanQueueDeclared, [priority: :high]},
          {CredoChecks.TestGlobalStateRequiresSync, [priority: :high]},
          {CredoChecks.TestSyncReasonRequired, [priority: :high]},
          {CredoChecks.MoxExpectRequiresVerify, [priority: :low]},

          #
          ## Test Quality Checks (jump_credo_checks)
          #
          # A suite stays green whether or not its tests assert anything, so
          # these are the checks least likely to be noticed missing.
          #
          # All five gate the build. The first run found 1000 findings across
          # 283 files, so they started out reporting under exit_status: 0
          # while that backlog was worked through; each now stands at zero,
          # and the gate keeps it there.
          #
          # UnusedLiveViewAssign and AvoidSocketAssignsInTest are deliberately
          # absent: both are structurally wrong for this codebase rather than
          # merely noisy. UnusedLiveViewAssign only looks within one module,
          # so it cannot see an assign written by a component and read by its
          # sibling event-handler module, nor one consumed by root.html.heex;
          # 70 of its 77 findings were that. AvoidSocketAssignsInTest wants
          # user-observable output, but 201 of its 218 findings were in unit
          # tests of socket-transformer functions, where socket.assigns is
          # the return value and there is no rendered output to assert on.
          {Jump.CredoChecks.VacuousTest, [priority: :low]},
          {Jump.CredoChecks.TestHasNoAssertions, [priority: :low]},
          {Jump.CredoChecks.WeakAssertion, [priority: :low]},
          {Jump.CredoChecks.ConditionalAssertion, [priority: :low]},
          {Jump.CredoChecks.AssertElementSelectorCanNeverFail, [priority: :low]},

          # A field set on the struct before change/cast is not a change: it
          # skips validation and an update silently drops it. Gating, since
          # lib/ was clean when it was enabled. Tests are excluded because
          # building an unsaved struct variant to feed a changeset is a
          # legitimate fixture there, and nothing in a test is persisted
          # through that path.
          {Jump.CredoChecks.AvoidModifyingStructBeforeChangeset, [files: %{excluded: ["test/"]}]},

          # ~w splits on whitespace after interpolation, so an interpolated
          # value containing a space silently becomes several list items.
          # Gating, since neither repo had an occurrence when it was enabled.
          {Jump.CredoChecks.NoWordSigilInterpolation, []},

          #
          ## Additional Maintainability Checks (low priority, only visible with --strict)
          #
          {Credo.Check.Refactor.ABCSize, [priority: :low, max_size: 50]},
          {Credo.Check.Readability.Specs, [priority: :low]},
          {Credo.Check.Readability.BlockPipe, [priority: :low]},
          {Credo.Check.Readability.SinglePipe, [priority: :low]},
          {Credo.Check.Warning.LeakyEnvironment, [priority: :low]},

          #
          ## Warnings
          #
          {Credo.Check.Warning.ApplicationConfigInModuleAttribute, []},
          {Credo.Check.Warning.BoolOperationOnSameValues, []},
          {Credo.Check.Warning.Dbg, []},
          {Credo.Check.Warning.ExpensiveEmptyEnumCheck, []},
          {Credo.Check.Warning.IExPry, []},
          {Credo.Check.Warning.IoInspect, []},
          # Disabled: we intentionally use inline Logger.info(msg, key: val) for domain-specific
          # data instead of global metadata. Global metadata is kept minimal (request_id, user_id, etc).
          # {Credo.Check.Warning.MissedMetadataKeyInLoggerConfig, []},
          {Credo.Check.Warning.OperationOnSameValues, []},
          {Credo.Check.Warning.OperationWithConstantResult, []},
          {Credo.Check.Warning.RaiseInsideRescue, []},
          {Credo.Check.Warning.SpecWithStruct, []},
          {Credo.Check.Warning.UnsafeExec, []},
          {Credo.Check.Warning.UnusedEnumOperation, []},
          {Credo.Check.Warning.UnusedFileOperation, []},
          {Credo.Check.Warning.UnusedKeywordOperation, []},
          {Credo.Check.Warning.UnusedListOperation, []},
          {Credo.Check.Warning.UnusedPathOperation, []},
          {Credo.Check.Warning.UnusedRegexOperation, []},
          {Credo.Check.Warning.UnusedStringOperation, []},
          {Credo.Check.Warning.UnusedTupleOperation, []},
          {Credo.Check.Warning.WrongTestFileExtension, []},
          {Credo.Check.Warning.UnsafeToAtom, []},

          #
          # Newly enabled checks for code quality
          #
          {Credo.Check.Refactor.UtcNowTruncate, []},
          {Credo.Check.Consistency.UnusedVariableNames, []},
          {Credo.Check.Design.SkipTestWithoutComment, []},
          {Credo.Check.Readability.ImplTrue, []},
          {Credo.Check.Refactor.DoubleBooleanNegation, []},
          {Credo.Check.Refactor.NegatedIsNil, []},
          {Credo.Check.Refactor.PassAsyncInTestCases, []},
          {Credo.Check.Warning.MapGetUnsafePass, []},
          {Credo.Check.Warning.MixEnv, []}
        ],
        disabled: [
          #
          # Whitespace and layout checks that `mix format --check-formatted`
          # already enforces: the formatter rewrites every violation these
          # report, over a superset of the files credo reads, and the gate
          # runs it first. Dropping them roughly halved the credo step, and
          # they could report nothing the formatter would let through.
          #
          {Credo.Check.Consistency.LineEndings, []},
          {Credo.Check.Consistency.SpaceAroundOperators, []},
          {Credo.Check.Consistency.SpaceInParentheses, []},
          {Credo.Check.Consistency.TabsOrSpaces, []},
          {Credo.Check.Readability.RedundantBlankLines, []},
          {Credo.Check.Readability.Semicolons, []},
          {Credo.Check.Readability.SpaceAfterCommas, []},
          {Credo.Check.Readability.TrailingBlankLine, []},
          {Credo.Check.Readability.TrailingWhiteSpace, []},
          #
          # Other disabled checks.
          #
          {Credo.Check.Consistency.MultiAliasImportRequireUse, []},
          {Credo.Check.Readability.AliasAs, []},
          {Credo.Check.Readability.MultiAlias, []},
          {Credo.Check.Readability.NestedFunctionCalls, []},
          {Credo.Check.Readability.OneArityFunctionInPipe, []},
          {Credo.Check.Readability.OnePipePerLine, []},
          {Credo.Check.Readability.SingleFunctionToBlockPipe, []},
          {Credo.Check.Readability.StrictModuleLayout, []},
          {Credo.Check.Readability.WithCustomTaggedTuple, []},
          {Credo.Check.Refactor.AppendSingleItem, []},
          {Credo.Check.Refactor.FilterReject, []},
          {Credo.Check.Refactor.IoPuts, []},
          {Credo.Check.Refactor.MapMap, []},
          {Credo.Check.Refactor.PipeChainStart, []},
          {Credo.Check.Refactor.RejectFilter, []}
        ]
      }
    }
  ]
}
