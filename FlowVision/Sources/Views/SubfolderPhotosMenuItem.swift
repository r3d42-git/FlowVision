import AppKit

final class SubfolderPhotosMenuItem: NSMenuItem, NSMenuItemValidation {
    private typealias Count = (count: Int, complete: Bool)
    private static let warningThreshold = 5_000
    private static var pendingEnables: [String: BlockOperation] = [:]
    private static let countQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    private static let label = NSLocalizedString("Show Photos from Subfolders", comment: "显示子文件夹中的照片")
    private let usesCurrentFolder: Bool
    private var folderURL: URL?
    private weak var browser: ViewController?
    private var operation: BlockOperation?

    init(usesCurrentFolder: Bool = false) {
        self.usesCurrentFolder = usesCurrentFolder
        super.init(title: Self.label + " (…)", action: #selector(changeSetting), keyEquivalent: "")
        target = self
        isEnabled = false
        NotificationCenter.default.addObserver(self, selector: #selector(trackingEnded(_:)),
                                               name: NSMenu.didEndTrackingNotification, object: nil)
    }

    required init(coder: NSCoder) { fatalError("This menu item is created programmatically") }

    deinit { operation?.cancel() }

    @objc private func trackingEnded(_ note: Notification) {
        if let closing = note.object as? NSMenu, closing === menu { cancelCount() }
    }

    func cancelCount() {
        operation?.cancel()
        operation = nil
    }

    func reset() {
        cancelCount()
        folderURL = nil
        updateLabel()
    }

    func countPhotos(in url: URL, for browser: ViewController) {
        cancelCount()
        self.browser = browser
        folderURL = url
        // AppKit runs a separate event-tracking loop while a menu is open.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            if self?.operation != nil { self?.updateLabel() }
        }
        operation = Self.requestCount(in: url, for: browser) { [weak self] task, count in
            guard let self, self.operation === task else { return }
            self.operation = nil
            self.updateLabel(count)
        }
    }

    private static func requestCount(in url: URL, for browser: ViewController,
                                     completion: @escaping (BlockOperation, Count) -> Void) -> BlockOperation {
        let showHidden = browser.publicVar.isShowHiddenFile
        let photoExtensions = Set(browser.publicVar.HandledImageAndRawExtensions)
        let task = BlockOperation()
        task.addExecutionBlock { [weak task] in
            guard let task, let count = SubfolderPhotoCounter.count(at: url, showHidden: showHidden,
                                                                    photoExtensions: photoExtensions,
                                                                    isCancelled: { task.isCancelled }) else { return }
            RunLoop.main.perform(inModes: [.common]) {
                if !task.isCancelled { completion(task, count) }
            }
        }
        countQueue.addOperation(task)
        return task
    }

    private func updateLabel(_ result: Count? = nil) {
        let suffix: String
        if let result {
            let number = NumberFormatter.localizedString(from: NSNumber(value: result.count), number: .decimal)
            suffix = result.complete ? number : "≥" + number
        } else {
            suffix = "…"
        }
        title = Self.label + " (" + suffix + ")"
        let folderKey = folderURL.flatMap(FolderContentScope.preferenceKey(for:))
        state = folderKey.map { globalVar.subfolderPhotoPaths.contains($0) } == true ? .on : .off
        isEnabled = folderKey != nil
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if usesCurrentFolder {
            guard let current = getMainViewController() else { return false }
            return !current.publicVar.isInLargeView && current.subfolderPhotosFolderURL != nil
        }
        return browser != nil && folderURL != nil
    }

    @objc private func changeSetting() {
        cancelCount()
        let destination = usesCurrentFolder ? getMainViewController() : browser
        guard let browser = destination, !usesCurrentFolder || !browser.publicVar.isInLargeView,
              let url = usesCurrentFolder ? browser.subfolderPhotosFolderURL : folderURL,
              let key = FolderContentScope.preferenceKey(for: url) else { return }
        if globalVar.subfolderPhotoPaths.contains(key) {
            Self.pendingEnables.removeValue(forKey: key)?.cancel()
            browser.setShowsSubfolderPhotos(false, for: key)
        } else {
            Self.verifyAndEnable(in: url, key: key, for: browser)
        }
    }

    // Files can arrive after the menu was opened. Authorize the change with a fresh count.
    private static func verifyAndEnable(in url: URL, key: String, for browser: ViewController) {
        guard pendingEnables[key] == nil, let window = browser.view.window else { return }
        var progress: NSAlert?
        let task = requestCount(in: url, for: browser) { [weak browser, weak window] _, count in
            defer { pendingEnables.removeValue(forKey: key) }
            if let progress, let parent = progress.window.sheetParent {
                parent.endSheet(progress.window, returnCode: .abort)
            }
            guard let browser, window?.isVisible == true, !globalVar.subfolderPhotoPaths.contains(key),
                  confirmIfNeeded(count) else { return }
            browser.setShowsSubfolderPhotos(true, for: key)
        }
        pendingEnables[key] = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak window] in
            guard !task.isFinished, !task.isCancelled, let window, window.isVisible, window.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Scanning...", comment: "扫描中...")
            alert.informativeText = url.lastPathComponent
            alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "取消"))
            progress = alert
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn, pendingEnables[key] === task {
                    task.cancel()
                    pendingEnables.removeValue(forKey: key)
                }
            }
        }
    }

    private static func confirmIfNeeded(_ result: Count) -> Bool {
        guard !result.complete || result.count > warningThreshold else { return true }
        let message: String
        if result.complete {
            let format = NSLocalizedString("This folder and its subfolders contain %@ photos. Loading their previews may take some time.", comment: "Large photo collection warning")
            let number = NumberFormatter.localizedString(from: NSNumber(value: result.count), number: .decimal)
            message = String(format: format, number)
        } else {
            message = NSLocalizedString("Only part of this folder could be counted. Loading the photos may take some time.", comment: "Incomplete photo count warning")
        }
        return showConfirmation(title: NSLocalizedString("Show photos from subfolders?", comment: "Confirm enabling the photo collection"),
                               message: message, confirmButtonText: NSLocalizedString("Continue", comment: "继续"))
    }
}
