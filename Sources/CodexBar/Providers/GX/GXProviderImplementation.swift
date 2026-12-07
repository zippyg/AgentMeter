import CodexBarCore
import CodexBarMacroSupport
import Foundation

@ProviderImplementationRegistration
struct GXProviderImplementation: ProviderImplementation {
    let id: UsageProvider = .gx

    @MainActor
    func presentation(context _: ProviderPresentationContext) -> ProviderPresentation {
        ProviderPresentation { _ in "local" }
    }

    @MainActor
    func isAvailable(context: ProviderAvailabilityContext) -> Bool {
        GXSpendLedger.isAvailable(environment: context.environment)
    }
}
