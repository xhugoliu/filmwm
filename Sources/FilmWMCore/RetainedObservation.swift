/// Strongly retains an observed target object alongside its invalidation callback, guaranteeing
/// that invalidation always runs while `target` is still alive — both on explicit `invalidate()`
/// and during `deinit`.
///
/// Swift's `NSKeyValueObservation` holds only a weak reference to the observed object. When
/// observing transient `NSRunningApplication` instances (from workspace notifications or refreshed
/// `runningApplications` snapshots), failing to strongly retain the target lets AppKit deallocate
/// it while KVO is still registered, leaving a dangling pointer in AppKit's
/// `runningApplicationNotificationCallback` hash table (`EXC_BAD_ACCESS` in `_hasASN:`).
public final class RetainedObservation<Target: AnyObject> {
    public let target: Target
    private var onInvalidate: (() -> Void)?

    public init(target: Target, onInvalidate: @escaping () -> Void) {
        self.target = target
        self.onInvalidate = onInvalidate
    }

    public var isValid: Bool {
        onInvalidate != nil
    }

    public func invalidate() {
        guard let invalidate = onInvalidate else { return }
        onInvalidate = nil
        invalidate()
    }

    deinit {
        invalidate()
    }
}
