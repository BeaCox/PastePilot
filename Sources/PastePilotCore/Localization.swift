import Foundation

private final class PastePilotCoreBundleToken {}

public let pastePilotResourceBundle: Bundle = {
    let name = "PastePilot_PastePilot"
    let bundleFilename = name + ".bundle"
    let coreBundleURL = Bundle(for: PastePilotCoreBundleToken.self).bundleURL
    let candidates = [
        Bundle.main.resourceURL,
        Bundle.main.bundleURL,
        Bundle.main.bundleURL.deletingLastPathComponent(),
        Bundle.main.executableURL?.deletingLastPathComponent(),
        coreBundleURL,
        coreBundleURL.deletingLastPathComponent(),
    ]
    for base in candidates.compactMap({ $0 }) {
        if let bundle = Bundle(url: base.appendingPathComponent(bundleFilename)) {
            return bundle
        }
    }
    if let loadedBundle = Bundle.allBundles.first(where: {
        $0.bundleURL.lastPathComponent == bundleFilename
    }) {
        return loadedBundle
    }
    return Bundle.main
}()

public extension String {
    var localized: String {
        NSLocalizedString(self, bundle: pastePilotResourceBundle, comment: "")
    }

    func localized(_ args: CVarArg...) -> String {
        String(
            format: NSLocalizedString(self, bundle: pastePilotResourceBundle, comment: ""),
            arguments: args
        )
    }
}
