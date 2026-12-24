import Ink
import SwiftUI
import VigilWire

/// The ticket and pane are the heading in the containing sheet.
struct MoveProofs: View {
    let answers: Move.MoveAnswers

    var body: some View {
        InkStack(.gap(.sm)) {
            line(answers.copy, answers.copyCheckpoint, "doc.on.doc")
            line(answers.release, answers.releaseCheckpoint, "desktopcomputer")
        }
    }

    private func line(_ words: String, _ checkpoint: String?, _ symbol: String) -> some View {
        InkRow(symbol: symbol) {
            InkStack(.gap(.xs)) {
                Text(words).ink()
                if let checkpoint {
                    Text("Checkpoint " + checkpoint.prefix(12)).ink(.caption.face(.code)).help(checkpoint)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
