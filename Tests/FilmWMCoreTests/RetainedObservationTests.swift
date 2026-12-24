import Foundation
import Testing
@testable import FilmWMCore

@Suite("RetainedObservation")
struct RetainedObservationTests {
    private final class MockTarget {
        let onDeinit: () -> Void

        init(onDeinit: @escaping () -> Void) {
            self.onDeinit = onDeinit
        }

        deinit {
            onDeinit()
        }
    }

    private final class LockedValues<Element>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Element] = []

        func append(_ value: Element) {
            lock.lock()
            storage.append(value)
            lock.unlock()
        }

        func snapshot() -> [Element] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private final class MockKVOObject: NSObject {
        @objc dynamic var policyValue: Int = 0
        private var registeredObservers: Set<ObjectIdentifier> = []
        let onDeinitWithActiveObservers: (Int) -> Void

        var activeObservers: Int {
            registeredObservers.count
        }

        init(onDeinitWithActiveObservers: @escaping (Int) -> Void) {
            self.onDeinitWithActiveObservers = onDeinitWithActiveObservers
        }

        override func addObserver(
            _ observer: NSObject,
            forKeyPath keyPath: String,
            options: NSKeyValueObservingOptions = [],
            context: UnsafeMutableRawPointer?
        ) {
            registeredObservers.insert(ObjectIdentifier(observer))
            super.addObserver(observer, forKeyPath: keyPath, options: options, context: context)
        }

        override func removeObserver(_ observer: NSObject, forKeyPath keyPath: String) {
            registeredObservers.remove(ObjectIdentifier(observer))
            super.removeObserver(observer, forKeyPath: keyPath)
        }

        override func removeObserver(
            _ observer: NSObject,
            forKeyPath keyPath: String,
            context: UnsafeMutableRawPointer?
        ) {
            registeredObservers.remove(ObjectIdentifier(observer))
            super.removeObserver(observer, forKeyPath: keyPath, context: context)
        }

        deinit {
            onDeinitWithActiveObservers(registeredObservers.count)
        }
    }

    @Test("Explicit invalidate runs before target deallocation and is idempotent")
    func explicitInvalidateBeforeTargetRelease() {
        var order: [String] = []
        weak var weakTarget: MockTarget?

        var handle: RetainedObservation<MockTarget>?
        do {
            let target = MockTarget {
                order.append("target.deinit")
            }
            weakTarget = target
            handle = RetainedObservation(target: target) {
                order.append("invalidate")
                #expect(weakTarget != nil)
            }
        }

        // Target must remain strongly retained after its local scope ends.
        #expect(weakTarget != nil)
        #expect(handle?.isValid == true)

        handle?.invalidate()
        handle?.invalidate()

        #expect(handle?.isValid == false)
        #expect(weakTarget != nil)
        #expect(order == ["invalidate"])

        handle = nil
        #expect(weakTarget == nil)
        #expect(order == ["invalidate", "target.deinit"])
    }

    @Test("Deinit automatically invalidates while target is still alive")
    func deinitInvalidatesBeforeTargetRelease() {
        var order: [String] = []
        weak var weakTarget: MockTarget?

        var table: [Int: RetainedObservation<MockTarget>] = [:]
        do {
            let target = MockTarget {
                order.append("target.deinit")
            }
            weakTarget = target
            table[1] = RetainedObservation(target: target) {
                order.append("invalidate")
                #expect(weakTarget != nil)
            }
        }

        #expect(weakTarget != nil)
        table.removeAll()

        #expect(weakTarget == nil)
        #expect(order == ["invalidate", "target.deinit"])
    }

    @Test("KVO observer is unregistered before observed NSObject deallocates")
    func kvoUnregisteredBeforeTargetDeallocates() {
        var activeAtDeinit: Int?
        let observedChanges = LockedValues<Int>()
        weak var weakObject: MockKVOObject?

        var handle: RetainedObservation<MockKVOObject>?
        do {
            let obj = MockKVOObject { remaining in
                activeAtDeinit = remaining
            }
            weakObject = obj
            let kvo = obj.observe(\.policyValue, options: [.old, .new]) { _, change in
                if let newValue = change.newValue {
                    observedChanges.append(newValue)
                }
            }
            handle = RetainedObservation(target: obj) {
                kvo.invalidate()
            }
        }

        #expect(weakObject != nil)
        #expect(weakObject?.activeObservers == 1)

        handle?.target.policyValue = 1
        handle?.target.policyValue = 2
        #expect(observedChanges.snapshot() == [1, 2])

        // Drop handle without calling invalidate() explicitly; deinit must unregister KVO first.
        handle = nil

        #expect(weakObject == nil)
        #expect(activeAtDeinit == 0)
    }

    @Test("Overwriting a dictionary slot invalidates the replaced target before releasing it")
    func overwritingSlotInvalidatesPreviousTargetBeforeDeinit() {
        var order: [String] = []
        weak var firstWeak: MockTarget?
        weak var secondWeak: MockTarget?

        var table: [Int: RetainedObservation<MockTarget>] = [:]
        do {
            let first = MockTarget { order.append("first.deinit") }
            firstWeak = first
            table[42] = RetainedObservation(target: first) {
                order.append("first.invalidate")
                #expect(firstWeak != nil)
            }
        }

        do {
            let second = MockTarget { order.append("second.deinit") }
            secondWeak = second
            table[42] = RetainedObservation(target: second) {
                order.append("second.invalidate")
                #expect(secondWeak != nil)
            }
        }

        #expect(firstWeak == nil)
        #expect(secondWeak != nil)
        #expect(order == ["first.invalidate", "first.deinit"])

        table.removeAll()
        #expect(secondWeak == nil)
        #expect(order == ["first.invalidate", "first.deinit", "second.invalidate", "second.deinit"])
    }
}
