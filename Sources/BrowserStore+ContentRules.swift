import WebKit

extension BrowserStore {
    func applyContentRules() async {
        let generation = nextContentRulesGeneration()
        let key = (profileID ?? ProfileStorage.originalID).uuidString
        let excluded = netShieldDisabledHosts
        var lists: [WKContentRuleList] = []
        if settings.blockTrackers { lists += await NetShield.lists(excludingHosts: excluded, profileKey: key) }
        if settings.blockThirdPartyCookies, let list = await ContentRules.thirdPartyCookieList(excludingHosts: excluded, profileKey: key) { lists.append(list) }
        guard generation == currentContentRulesGeneration else { return }
        var controllers: [ObjectIdentifier: WKUserContentController] = [:]
        for config in [standardConfiguration, privateConfiguration].compactMap({ $0 }) {
            controllers[ObjectIdentifier(config.userContentController)] = config.userContentController
        }
        for tab in tabs {
            guard let controller = tab.loadedWebView?.configuration.userContentController else { continue }
            controllers[ObjectIdentifier(controller)] = controller
        }
        for controller in controllers.values {
            for old in ruleLists { controller.remove(old) }
            for list in lists { controller.add(list) }
        }
        ruleLists = lists
        Task.detached(priority: .utility) {
            await NetShield.pruneStale()
        }
    }

    func refreshNetShieldIfNeeded() async {
        guard settings.blockTrackers, await NetShieldUpdater.shared.update(force: false) else { return }
        await applyContentRules()
    }
}
