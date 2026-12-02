import Foundation
import VMCore

/// Changes to who may use a VM that need the person at the Mac to say yes in Tandem itself.
///
/// The `tandem` command is the Mac user's own tool, but any program running as that user can run it, an AI
/// tool with a shell included. So the few requests that widen what AI tools may do are not carried out on
/// the command's word alone: Tandem shows what is asked and waits for an answer. Making access narrower
/// needs no approval. (AI tools connected through the MCP server are refused these changes outright, see
/// `AIAuthorization`.)
public enum AccessApproval {
    /// How long Tandem waits for an answer before it takes silence for "no".
    public static let timeout: TimeInterval = 60

    /// The person's answer. `unavailable`: Tandem could not show the question (no screen to show it on).
    public enum Answer: Equatable, Sendable { case approved, denied, timedOut, unavailable }

    /// Shows the question and returns the answer. The app supplies it; tests supply their own.
    public typealias Ask = @MainActor (_ vmName: String, _ change: String) async -> Answer

    /// What the request would do to the VM's present state, in the words shown to the person, or nil when it
    /// widens nothing and so needs no approval.
    ///
    /// - `sharing`: a higher AI level, or commands for more callers.
    /// - `snapshot.delete`: only when the snapshot is the baseline (deleting it lifts the limit on reverts).
    /// - `snapshot.baseline`: taking the baseline away or moving it to another snapshot. Marking a first
    ///   baseline only narrows what AI tools may do.
    public static func change(op: ControlOp, args: [String: JSON], tier: AITier, commands: CommandAccess,
                              baseline: UUID?, baselineName: String?, target: UUID?, targetName: String?) -> String? {
        switch op {
        case .sharing:
            var parts: [String] = []
            if let wanted = args["aiTier"]?.string.flatMap(AITier.init(rawValue:)), wanted > tier {
                parts.append("raise the AI level from \(tier.label) to \(wanted.label). \(wanted.summary)")
            }
            if let wanted = args["commands"]?.string.flatMap(CommandAccess.init(rawValue:)), wanted.rank > commands.rank {
                parts.append("let more callers run commands inside it: from “\(commands.label)” to “\(wanted.label)”.")
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\nAlso: ")
        case .snapshotDelete:
            guard let baseline, baseline == target else { return nil }
            let name = targetName.map { " “\($0)”" } ?? ""
            return "delete its baseline snapshot\(name). Without a baseline, an AI tool with the Full level may go back to any snapshot."
        case .snapshotBaseline:
            guard let baseline, baseline != target else { return nil }
            let old = baselineName.map { "“\($0)”" } ?? "the present one"
            if let targetName, target != nil { return "move the baseline snapshot from \(old) to “\(targetName)”. The baseline is the one snapshot AI tools may go back to." }
            return "remove the baseline snapshot mark (\(old)). Without a baseline, an AI tool with the Full level may go back to any snapshot."
        default:
            return nil
        }
    }

    /// Whether a request is one of those that can change who may use a VM, whatever it turns out to do.
    /// These are written to the activity log for every client.
    public static func concernsAccess(op: ControlOp?, args: [String: JSON]) -> Bool {
        switch op {
        case .sharing: return args["aiTier"] != nil || args["commands"] != nil
        case .snapshotDelete, .snapshotBaseline: return true
        default: return false
        }
    }

    /// Carries a change through approval: nothing to do when `change` is nil, otherwise the person is asked
    /// and anything but a yes is a refusal.
    @MainActor
    public static func require(_ change: String?, vmName: String, ask: Ask?) async throws {
        guard let change else { return }
        let how = "Make the change in Tandem itself (\(AIAuthorization.settingPath), or Snapshot Manager)."
        guard let ask else {
            throw ControlError.refused("This change to “\(vmName)” needs approval in Tandem, and Tandem cannot ask for it here.", detail: how)
        }
        switch await ask(vmName, change) {
        case .approved: return
        case .denied:
            throw ControlError.refused("The change to “\(vmName)” was not approved in Tandem.", detail: nil)
        case .timedOut:
            throw ControlError.refused("Nobody approved the change to “\(vmName)” in Tandem within \(Int(timeout)) seconds, so it was not made.", detail: how)
        case .unavailable:
            throw ControlError.refused("This change to “\(vmName)” needs approval in Tandem, and Tandem could not show the question.", detail: how)
        }
    }
}

/// Bounds on what a control request may ask for.
public enum ControlLimits {
    /// The longest a request may ask Tandem to wait for a VM (start, resume, shut down, suspend).
    public static let maxWaitSeconds = 600

    /// The wait a request gets: what it asked for, kept between 1 second and `maxWaitSeconds`.
    public static func wait(_ requested: Int?, default standard: Int) -> Double {
        Double(min(max(requested ?? standard, 1), maxWaitSeconds))
    }
}
