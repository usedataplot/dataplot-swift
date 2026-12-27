import Foundation

/// Getting events to the ingestion service: batches, retries and pauses.
extension Core {
  func add(_ event: QueuedEvent) {
    let dropped = outbox.add(event, atMost: options.maxQueueSize)
    if dropped > 0 { log("dropped the \(dropped) oldest unsent events: the queue is full") }
    log("queued \(event.name)")
    if outbox.events.count >= options.flushAt, retryTimer == nil {
      Task { await send() }
    } else {
      scheduleFlush()
    }
  }

  /// Whether there is a key and a host.
  var isReady: Bool { !options.apiKey.isEmpty && options.url != nil }

  /// Sends every waiting event now.
  func send() async {
    let previous = sending
    let task = Task {
      await previous?.value
      await drain()
    }
    sending = task
    await task.value
  }

  private func drain() async {
    cancelTimers()
    while !outbox.events.isEmpty, !isRefused, isReady {
      let pause = pausedUntil.timeIntervalSince(outside.now())
      // Flushing early does not end a pause: wake up when it does.
      if pause > 0 { return scheduleRetry(pause) }
      switch await deliver(outbox.nextBatch()) {
      case .done: failures = 0
      case .retry(let delay):
        failures += 1
        return scheduleRetry(delay ?? backoff(failures))
      case .pause(let delay): pausedUntil = outside.now().addingTimeInterval(delay)
      case .stop: return
      }
    }
  }

  private enum Outcome {
    case done, stop
    case retry(after: TimeInterval?)
    case pause(TimeInterval)
  }

  /// Sends one batch and removes from the queue whatever must not be sent again.
  private func deliver(_ batch: ArraySlice<QueuedEvent>) async -> Outcome {
    let data: Data
    let response: HTTPURLResponse
    do {
      (data, response) = try await request(
        "/v1/events", body: QueuedEvent.body(batch, sentAt: outside.now()))
    } catch {
      log("could not reach \(options.host), will retry: \(error.localizedDescription)")
      return .retry(after: nil)
    }
    let status = response.statusCode
    switch status {
    case 200..<300:
      outbox.remove(batch)
      log("sent \(batch.count) events\(rejections(data))")
      return .done
    case 401:
      refuse()
      return .stop
    case 402:
      outbox.remove(batch)
      log("dropped \(batch.count) events: the allowance is used up (402), pausing")
      return .pause(retryAfter(response) ?? Retry.pause)
    case 413 where batch.count > 1:
      log("batch too large (413): splitting \(batch.count) events in two")
      let half = (batch.count + 1) / 2
      for part in [batch.prefix(half), batch.dropFirst(half)] {
        let outcome = await deliver(part)
        guard case .done = outcome else { return outcome }
      }
      return .done
    case 408, 429, 500...:
      log("the server answered \(status), will retry")
      return .retry(after: status == 429 ? retryAfter(response) : nil)
    default:
      // Sending the same request again cannot help.
      outbox.remove(batch)
      log("dropped \(batch.count) events: the server answered \(status)")
      return .done
    }
  }

  func request(_ path: String, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
    guard let url = options.url else { throw URLError(.badURL) }
    var request = URLRequest(
      url: url.appendingPathComponent(path), timeoutInterval: options.timeout)
    request.setValue("Bearer \(options.apiKey)", forHTTPHeaderField: "Authorization")
    if let body {
      request.httpMethod = "POST"
      request.httpBody = body
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    return try await outside.send(request)
  }

  func refuse() {
    isRefused = true
    warn("the API key was refused (401): stopped sending")
  }

  private func rejections(_ data: Data) -> String {
    struct Answer: Decodable {
      struct Rejection: Decodable { let code, message: String }
      let rejected: [Rejection]
    }
    guard options.debug, let answer = try? JSONDecoder().decode(Answer.self, from: data),
      !answer.rejected.isEmpty
    else { return "" }
    return ", rejected: "
      + answer.rejected.map { "\($0.code), \($0.message)" }.joined(separator: "; ")
  }

  // MARK: Timers

  func backoff(_ failures: Int) -> TimeInterval {
    Retry.backoff(failures, random: outside.random())
  }

  private func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
    Retry.after(response, now: outside.now())
  }

  func after(
    _ delay: TimeInterval, _ action: @escaping @Sendable (isolated Core) async -> Void
  ) -> Task<Void, Never> {
    let sleep = outside.sleep
    // Weak: a client nobody holds any more must not live on for its timer.
    return Task { [weak self] in
      guard (try? await sleep(delay)) != nil, !Task.isCancelled, let self else { return }
      await action(self)
    }
  }

  func scheduleFlush() {
    guard flushTimer == nil, retryTimer == nil, !isClosed else { return }
    flushTimer = after(options.flushInterval) {
      $0.flushTimer = nil
      await $0.send()
    }
  }

  private func scheduleRetry(_ delay: TimeInterval) {
    cancelTimers()
    guard !isClosed else { return }
    log("next attempt in \(delay) s")
    retryTimer = after(delay) {
      $0.retryTimer = nil
      await $0.send()
    }
  }

  func cancelTimers() {
    flushTimer?.cancel()
    retryTimer?.cancel()
    flushTimer = nil
    retryTimer = nil
  }
}
