//
//  PaperACues.swift
//  OralableApp
//
//  27 November Paper A awake calibration. Five housing taps at 1:00,
//  then three 5-second maximum clenches with 30 seconds of rest,
//  then 25%, 50%, and 75% holds. Mac Dual A keeps DualProtocolACues.
//

import Foundation

enum PaperACues {
    /// Five minutes, taps fixed at 1:00.
    static let sessionDurationSeconds: TimeInterval = 300

    static let cues: [DualProtocolACue] = [
        DualProtocolACue(startSeconds: 0, endSeconds: 60, text: "REST quiet — stay still, jaw relaxed"),
        DualProtocolACue(startSeconds: 60, endSeconds: 70, text: "FIVE sync taps — firm, rhythmic taps on housing"),
        DualProtocolACue(startSeconds: 70, endSeconds: 100, text: "REST — settle after taps"),
        DualProtocolACue(startSeconds: 100, endSeconds: 105, text: "MVC 1 — maximum clench, hold 5 s"),
        DualProtocolACue(startSeconds: 105, endSeconds: 135, text: "REST 30 s — jaw relaxed"),
        DualProtocolACue(startSeconds: 135, endSeconds: 140, text: "MVC 2 — maximum clench, hold 5 s"),
        DualProtocolACue(startSeconds: 140, endSeconds: 170, text: "REST 30 s — jaw relaxed"),
        DualProtocolACue(startSeconds: 170, endSeconds: 175, text: "MVC 3 — maximum clench, hold 5 s"),
        DualProtocolACue(startSeconds: 175, endSeconds: 205, text: "REST 30 s — jaw relaxed"),
        DualProtocolACue(startSeconds: 205, endSeconds: 210, text: "25% clench — about a quarter of maximum, hold 5 s"),
        DualProtocolACue(startSeconds: 210, endSeconds: 225, text: "REST — jaw relaxed"),
        DualProtocolACue(startSeconds: 225, endSeconds: 230, text: "50% clench — about half of maximum, hold 5 s"),
        DualProtocolACue(startSeconds: 230, endSeconds: 245, text: "REST — jaw relaxed"),
        DualProtocolACue(startSeconds: 245, endSeconds: 250, text: "75% clench — about three quarters of maximum, hold 5 s"),
        DualProtocolACue(startSeconds: 250, endSeconds: 265, text: "REST — jaw relaxed"),
        DualProtocolACue(startSeconds: 265, endSeconds: 280, text: "SWALLOW — a few swallows, then still"),
        DualProtocolACue(startSeconds: 280, endSeconds: 300, text: "SPEECH — read a short passage aloud")
    ]

    static func cue(at elapsed: TimeInterval) -> DualProtocolACue {
        for cue in cues where elapsed >= cue.startSeconds && elapsed < cue.endSeconds {
            return cue
        }
        return cues.last ?? DualProtocolACue(startSeconds: 280, endSeconds: 300, text: "SPEECH — read a short passage aloud")
    }
}
