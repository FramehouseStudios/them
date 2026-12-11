import Foundation

#if DEBUG
nonisolated enum UITestLaunchConfiguration {
    static func applyIfNeeded(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) {
        guard arguments.contains("--ui-testing") else { return }

        if arguments.contains("--ui-reset-state"),
           !arguments.contains("--ui-preserve-state"),
           let bundleID = Bundle.main.bundleIdentifier {
            defaults.removePersistentDomain(forName: bundleID)
            if defaults === UserDefaults.standard {
                BackendAuthClient.clearRememberedLoginCredentials()
                if !BackendAuthClient.resetCredentialStateForUITesting() {
                    assertionFailure("UI-test credential reset could not clear Keychain state")
                }
            }
            // Owner-scoped journals (including the anonymous owner used while
            // signed out) would otherwise carry the previous test's page into
            // this launch's supposedly empty Studio.
            ScreenplayLiveDraftFileStore.removeAllForUITesting()
            ScreenplayDraftSaveOutbox.resetStoredQueueForUITesting()
            ScreenplayOutlineMutationOutbox.resetStoredQueueForUITesting()
        }

        if arguments.contains("--ui-seed-remembered-login"),
           defaults === UserDefaults.standard {
            let account = BackendLocalDemoAccount.standard
            _ = BackendAuthClient.persistRememberedLoginCredentials(
                email: account.email,
                password: account.password,
                rememberEmail: true,
                savePassword: true
            )
        }

        defaults.set("stub", forKey: "studio_debug_submit_transport_mode")
        defaults.set("turn_based", forKey: "clementine_voice_transport_mode")

        if arguments.contains("--ui-realtime-stub") {
            defaults.set("realtime_preview", forKey: "clementine_voice_transport_mode")
            defaults.set("stub", forKey: "clementine_realtime_supplier_mode")
        }

        if arguments.contains("--ui-realtime-network-fault") {
            defaults.set("realtime_preview", forKey: "clementine_voice_transport_mode")
            defaults.set("stub", forKey: "clementine_realtime_supplier_mode")
        }

        if arguments.contains("--ui-route-page") {
            defaults.set("page", forKey: "studio.prompt.routing.mode")
        } else if arguments.contains("--ui-route-voice-pin") {
            defaults.set("voicePin", forKey: "studio.prompt.routing.mode")
        }

        if arguments.contains("--ui-skip-onboarding") {
            defaults.set("UITest Writer", forKey: "her.preferredName")
            defaults.set(true, forKey: "her.isScreenwriter")
            defaults.set("screenwriter", forKey: "her.creativeIdentity")
            defaults.set(0.98, forKey: "her.creativeIdentityStrength")
        }

        copyLaunchArgumentValue("studio_debug_seed_structural_token", from: arguments, to: defaults)
        copyLaunchArgumentValue("studio_auto_insert", from: arguments, to: defaults)
        copyLaunchArgumentValue("studio_debug_submit_transport_mode", from: arguments, to: defaults)
        copyLaunchArgumentValue("studio_debug_load_project_id", from: arguments, to: defaults)
        copyLaunchArgumentValue("studio_debug_load_project_version_id", from: arguments, to: defaults)
        copyLaunchArgumentInt("studio_debug_load_project_token", from: arguments, to: defaults)
        copyLaunchArgumentInt("studio_debug_load_project_ack_token", from: arguments, to: defaults)

        copyEnvironmentValue("THEM_UITEST_BACKEND_BASE_URL", from: environment, to: "backend_base_url", defaults: defaults)
        seedCredentialEnvironmentValues(from: environment, defaults: defaults)
        copyEnvironmentValue("THEM_UITEST_CLIENT_TOKEN_BASE_URL", from: environment, to: "client_token_base_url", defaults: defaults)
        copyEnvironmentDouble("THEM_UITEST_CLIENT_TOKEN_CACHED_AT", from: environment, to: "client_token_cached_at", defaults: defaults)
        copyEnvironmentValue("THEM_UITEST_AUTH_DEBUG_ACCESS_TOKEN", from: environment, to: "auth_debug_access_token", defaults: defaults)
        copyEnvironmentBool("THEM_UITEST_AUTH_DEBUG_ACCESS_TOKEN_ENABLED", from: environment, to: "auth_debug_access_token_enabled", defaults: defaults)
        copyEnvironmentValue("THEM_UITEST_AUTH_DEBUG_REFRESH_TOKEN", from: environment, to: "auth_debug_refresh_token", defaults: defaults)
        copyEnvironmentBool("THEM_UITEST_AUTH_SIGNED_IN", from: environment, to: "auth_signed_in", defaults: defaults)
        copyEnvironmentValue("THEM_UITEST_STUDIO_FULL_THREAD_STATE_JSON", from: environment, to: "studio.full.thread.state.v1", defaults: defaults)
        copyEnvironmentValue("THEM_UITEST_STUDIO_ASK_NOTE_HISTORY_JSON", from: environment, to: "studio.ask.note.history.v2", defaults: defaults)
        copyEnvironmentValue("THEM_UITEST_STUDIO_DIFF_ACKNOWLEDGED_JSON", from: environment, to: "studio.diff.keep-current.v1", defaults: defaults)
        copyEnvironmentValue("THEM_UITEST_STUDIO_DIFF_ACKNOWLEDGED_WRITEIDS_JSON", from: environment, to: "studio.diff.keep-current.writeids.v1", defaults: defaults)
        copyEnvironmentValue("THEM_UITEST_STUDIO_APPLIED_MEMORY_JSON", from: environment, to: "studio_latest_applied_memory_v1", defaults: defaults)
        defaults.synchronize()
    }

    private static func seedCredentialEnvironmentValues(
        from environment: [String: String],
        defaults: UserDefaults
    ) {
        guard defaults === UserDefaults.standard else {
            copyEnvironmentValue("THEM_UITEST_APP_TOKEN", from: environment, to: "app_token", defaults: defaults)
            copyEnvironmentValue("THEM_UITEST_USER_ID", from: environment, to: "user_id", defaults: defaults)
            copyEnvironmentValue("THEM_UITEST_CLIENT_TOKEN", from: environment, to: "client_token", defaults: defaults)
            copyEnvironmentValue("THEM_UITEST_CLIENT_TOKEN_EXPIRY", from: environment, to: "client_token_expiry", defaults: defaults)
            return
        }

        if let appToken = nonEmptyEnvironmentValue("THEM_UITEST_APP_TOKEN", in: environment) {
            assert(BackendAuthClient.persistSharedAppTokenForUITesting(appToken))
        }
        if let userID = nonEmptyEnvironmentValue("THEM_UITEST_USER_ID", in: environment) {
            assert(BackendAuthClient.persistSharedUserID(userID))
        }
        if let clientToken = nonEmptyEnvironmentValue("THEM_UITEST_CLIENT_TOKEN", in: environment) {
            let expiry = nonEmptyEnvironmentValue("THEM_UITEST_CLIENT_TOKEN_EXPIRY", in: environment)
            let baseURL = nonEmptyEnvironmentValue("THEM_UITEST_CLIENT_TOKEN_BASE_URL", in: environment)
            assert(BackendAuthClient.persistSharedClientToken(
                clientToken,
                expiryRaw: expiry,
                baseURLRaw: baseURL
            ))
        }
    }

    private static func nonEmptyEnvironmentValue(
        _ key: String,
        in environment: [String: String]
    ) -> String? {
        let value = (environment[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func shouldBypassStudioHydration(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        guard arguments.contains("--ui-testing") else { return false }
        return arguments.contains("--ui-show-draft-conflict")
            || arguments.contains("--ui-show-pending-screenplay-question")
            || arguments.contains("--ui-seed-companion-signal")
            || hasStructuralStudioFixture(arguments: arguments)
            || hasIsolatedPageSubmitFixture(arguments: arguments)
    }

    private static func hasIsolatedPageSubmitFixture(arguments: [String]) -> Bool {
        // A synthetic page must not wait behind unrelated project-network hydration.
        // Explicit restore requests and backend submissions still use real hydration.
        guard !arguments.contains(where: { $0.hasPrefix("-studio_debug_load_project") }),
              let promptIndex = arguments.firstIndex(of: "--ui-auto-submit-page-prompt"),
              arguments.indices.contains(promptIndex + 1),
              let modeIndex = arguments.firstIndex(of: "-studio_debug_submit_transport_mode"),
              arguments.indices.contains(modeIndex + 1) else { return false }
        let prompt = arguments[promptIndex + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = arguments[modeIndex + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !prompt.isEmpty && !prompt.hasPrefix("-") && ["stub", "structural-quality-stub"].contains(mode)
    }

    static func shouldRunAuthRefreshSmoke(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        arguments.contains("--ui-testing") &&
            arguments.contains("--ui-auth-refresh-smoke")
    }

    static func hasStructuralStudioFixture(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        guard arguments.contains("--ui-testing"),
              let index = arguments.firstIndex(of: "-studio_debug_seed_structural_token") else {
            return false
        }
        let valueIndex = arguments.index(after: index)
        guard arguments.indices.contains(valueIndex),
              let token = Int(arguments[valueIndex].trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        return token > 0
    }

    static func argumentValue(_ key: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: key), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func offlineSaveMarker(
        projectID: String, versionID: String, acknowledgedToken: Int,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> String? {
        guard arguments.contains("--ui-screenplay-save-network-fault"),
              !projectID.isEmpty, !versionID.isEmpty, acknowledgedToken > 0,
              argumentValue("-studio_debug_load_project_id", in: arguments) == projectID,
              argumentValue("-studio_debug_load_project_version_id", in: arguments) == versionID,
              argumentValue("-studio_debug_load_project_token", in: arguments) == String(acknowledgedToken),
              let marker = argumentValue("--ui-screenplay-save-network-fault-marker", in: arguments),
              !marker.isEmpty else { return nil }
        return marker
    }

    private static func copyLaunchArgumentValue(
        _ key: String,
        from arguments: [String],
        to defaults: UserDefaults
    ) {
        guard let index = arguments.firstIndex(of: "-\(key)") else { return }
        let valueIndex = arguments.index(after: index)
        guard arguments.indices.contains(valueIndex) else { return }
        defaults.set(arguments[valueIndex], forKey: key)
    }

    private static func copyLaunchArgumentInt(
        _ key: String,
        from arguments: [String],
        to defaults: UserDefaults
    ) {
        guard let index = arguments.firstIndex(of: "-\(key)") else { return }
        let valueIndex = arguments.index(after: index)
        guard arguments.indices.contains(valueIndex),
              let value = Int(arguments[valueIndex].trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        defaults.set(value, forKey: key)
    }

    private static func copyEnvironmentValue(
        _ environmentKey: String,
        from environment: [String: String],
        to defaultsKey: String,
        defaults: UserDefaults
    ) {
        guard let value = normalizedEnvironmentValue(environment[environmentKey]) else { return }
        defaults.set(value, forKey: defaultsKey)
    }

    private static func copyEnvironmentDouble(
        _ environmentKey: String,
        from environment: [String: String],
        to defaultsKey: String,
        defaults: UserDefaults
    ) {
        guard let raw = normalizedEnvironmentValue(environment[environmentKey]),
              let value = Double(raw) else { return }
        defaults.set(value, forKey: defaultsKey)
    }

    private static func copyEnvironmentBool(
        _ environmentKey: String,
        from environment: [String: String],
        to defaultsKey: String,
        defaults: UserDefaults
    ) {
        guard let raw = normalizedEnvironmentValue(environment[environmentKey]) else { return }
        let normalized = raw.lowercased()
        let value = ["1", "true", "yes", "on"].contains(normalized)
        defaults.set(value, forKey: defaultsKey)
    }

    private static func normalizedEnvironmentValue(_ raw: String?) -> String? {
        let value = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
#endif
