import Foundation

extension SessionController {
    func openRemoteApp(
        named rawName: String,
        openDelayMs: Int = PortraitDeckTile.defaultOpenDelayMs,
        submitDelayMs: Int = PortraitDeckTile.defaultSubmitDelayMs
    ) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, isControlling, !secureInput else { return }

        local.appLaunchTask?.cancel()
        local.appLaunchGeneration &+= 1
        let generation = local.appLaunchGeneration
        let openDelay = UInt64(PortraitDeckTile.clampedOpenDelay(openDelayMs)) * 1_000_000
        let submitDelay = UInt64(PortraitDeckTile.clampedSubmitDelay(submitDelayMs)) * 1_000_000
        let isPC = info.platform == .pc

        local.appLaunchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.local.appLaunchGeneration == generation {
                    self.local.appLaunchTask = nil
                }
            }

            if isPC {
                self.typeKey(.command)
            } else {
                self.typeKey(.space, modifiers: [.command])
            }

            do {
                try await Task.sleep(nanoseconds: openDelay)
            } catch {
                return
            }
            guard !Task.isCancelled, self.local.appLaunchGeneration == generation, self.isControlling, !self.secureInput else { return }

            _ = self.sendLauncherQuery(name)

            do {
                try await Task.sleep(nanoseconds: submitDelay)
            } catch {
                return
            }
            guard !Task.isCancelled, self.local.appLaunchGeneration == generation, self.isControlling, !self.secureInput else { return }

            self.typeKey(.returnKey)
        }
    }
}
