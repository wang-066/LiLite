import AVFoundation
import Combine
import Foundation
import UIKit

/// One owner for the app's audio session activation state. Players announce an intent to play
/// before starting; observed engines keep the session active while they are actually playing.
@MainActor final class AudioSessionCoordinator {
  static let shared = AudioSessionCoordinator()
  private final class Observed {
    weak var engine: (any PlaybackEngine)?
    var kvo: NSKeyValueObservation?
    var cancellable: AnyCancellable?
    init(_ engine: any PlaybackEngine) { self.engine = engine }
  }

  private var observed: [ObjectIdentifier: Observed] = [:]
  private var starting: Set<ObjectIdentifier> = []
  private var startTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
  private var offTask: Task<Void, Never>?
  private var handoffs = 0
  private var handoffTask: Task<Void, Never>?
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var notes: [NSObjectProtocol] = []
  private var active = false
  private var interrupted = false
  private var forcedOff = false
  private var activations = 0
  private var deactivations = 0
  var diagnosticSummary: String {
    "observed=\(observed.count) 激活=\(activations) 释放=\(deactivations)"
  }

  private init() {
    let center = NotificationCenter.default
    notes.append(
      center.addObserver(
        forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
      ) { [weak self] note in
        Task { @MainActor in self?.interruption(note) }
      })
    if #available(iOS 27, *) {
      notes.append(
        center.addObserver(
          forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
          Task { @MainActor in self?.inactive() }
        })
    }
  }

  /// Hold the session while a finished queue item hands off to the next. This is an explicit
  /// lease so an idle ListenQueue player never pins the session for the whole app lifetime.
  func beginHandoff() {
    handoffs += 1
    if backgroundTask == .invalid {
      backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Pili next item") {
        [weak self] in
        Task { @MainActor in
          guard let self else { return }
          self.endBackgroundHandoff()
          self.handoffs = 0
          self.handoffTask?.cancel()
          self.handoffTask = nil
          self.reconcile()
        }
      }
    }
    handoffTask?.cancel()
    handoffTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(30))
      guard !Task.isCancelled, let self else { return }
      self.handoffs = 0
      self.handoffTask = nil
      self.endBackgroundHandoff()
      self.reconcile()
    }
    reconcile()
  }
  func endHandoff() {
    guard handoffs > 0 else { return }
    handoffs = 0
    handoffTask?.cancel()
    handoffTask = nil
    endBackgroundHandoff()
    reconcile()
  }
  private func endBackgroundHandoff() {
    guard backgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
  }

  private func interruption(_ note: Notification) {
    guard
      let code = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber,
      let kind = AVAudioSession.InterruptionType(rawValue: code.uintValue)
    else { return }
    switch kind {
    case .began:
      interrupted = true
      offTask?.cancel()
      offTask = nil
      active = false
    case .ended:
      interrupted = false
    @unknown default:
      break
    }
  }

  private func inactive() {
    interrupted = true
    offTask?.cancel()
    offTask = nil
    active = false
  }

  /// Register a player once. Repeated calls are no-ops.
  func observe(_ engine: any PlaybackEngine) {
    let id = ObjectIdentifier(engine)
    guard observed[id] == nil else { return }
    let entry = Observed(engine)
    if let player = engine as? AVPlayer {
      entry.kvo = player.observe(\.timeControlStatus, options: [.initial, .new]) {
        [weak self] _, _ in
        Task { @MainActor in self?.reconcile() }
      }
    } else {
      entry.cancellable = engine.statePublisher.sink { [weak self] _ in
        Task { @MainActor in self?.reconcile() }
      }
    }
    observed[id] = entry
  }

  func unobserve(_ engine: any PlaybackEngine) {
    let id = ObjectIdentifier(engine)
    guard let entry = observed.removeValue(forKey: id) else { return }
    entry.kvo?.invalidate()
    entry.cancellable?.cancel()
    starting.remove(id)
    startTasks.removeValue(forKey: id)?.cancel()
    reconcile()
  }

  /// Call immediately before an actual play/playImmediately, after setting the category.
  func willPlay(_ engine: any PlaybackEngine) {
    forcedOff = false
    interrupted = false
    observe(engine)
    let id = ObjectIdentifier(engine)
    starting.insert(id)
    startTasks.removeValue(forKey: id)?.cancel()
    startTasks[id] = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(1.5))
      guard !Task.isCancelled, let self, self.starting.contains(id) else { return }
      self.starting.remove(id)
      self.startTasks.removeValue(forKey: id)
      self.reconcile()
    }
    reconcile()
  }

  /// Called when a sleep-timer action intentionally tears the app down.
  func forceDeactivate() {
    forcedOff = true
    interrupted = false
    starting.removeAll()
    for task in startTasks.values { task.cancel() }
    startTasks.removeAll()
    handoffs = 0
    handoffTask?.cancel()
    handoffTask = nil
    endBackgroundHandoff()
    offTask?.cancel()
    offTask = nil
    deactivate()
  }

  private func reconcile() {
    for (id, entry) in Array(observed) where entry.engine == nil {
      entry.kvo?.invalidate()
      entry.cancellable?.cancel()
      observed.removeValue(forKey: id)
      starting.remove(id)
      startTasks.removeValue(forKey: id)?.cancel()
    }
    for id in Array(starting) {
      guard let engine = observed[id]?.engine else {
        starting.remove(id)
        startTasks.removeValue(forKey: id)?.cancel()
        continue
      }
      if engine.timeControlStatus != .paused {
        starting.remove(id)
        startTasks.removeValue(forKey: id)?.cancel()
      }
    }
    let wantsActive =
      handoffs > 0 || !starting.isEmpty
      || observed.values.contains { ($0.engine?.timeControlStatus ?? .paused) != .paused }
    if interrupted || forcedOff {
      offTask?.cancel()
      offTask = nil
      if active { active = false }
      return
    }
    if wantsActive {
      offTask?.cancel()
      offTask = nil
      if !active { activate() }
    } else if active {
      scheduleOff()
    }
  }

  private func activate() {
    do {
      try AVAudioSession.sharedInstance().setActive(true)
      active = true
      activations += 1
    } catch {
      active = false
      Task { await DiagnosticJournal.shared.add("音频会话", "激活失败：\(error.localizedDescription)") }
    }
  }

  private func scheduleOff() {
    guard offTask == nil else { return }
    offTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(350))
      guard !Task.isCancelled, let self else { return }
      self.offTask = nil
      guard !self.interrupted, !self.forcedOff else { return }
      let wants =
        self.handoffs > 0 || !self.starting.isEmpty
        || self.observed.values.contains { ($0.engine?.timeControlStatus ?? .paused) != .paused }
      if !wants {
        self.deactivate()
      } else if !self.active {
        self.activate()
      }
    }
  }

  private func deactivate() {
    guard active else { return }
    active = false
    do {
      try AVAudioSession.sharedInstance().setActive(
        false, options: .notifyOthersOnDeactivation)
      deactivations += 1
    } catch {
      Task { await DiagnosticJournal.shared.add("音频会话", "释放失败：\(error.localizedDescription)") }
    }
  }
}
