actor HeldArtworkObserver {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    private(set) var completed = false

    func hold() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }

    func complete() {
        completed = true
    }
}
