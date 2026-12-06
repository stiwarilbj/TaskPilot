import CoreFoundation
import Foundation
import OSLog

final class AgentAutomationBridge {
    private let displayService: DisplayService
    private let accessibility: AccessibilityController
    private let capture: ScreenCaptureService
    private let taskTools = TaskToolExecutor()
    private let ownershipLock = NSLock()
    private var activeLease: TaskLease?
    // Aggregate numbers only; no capture/target contents or generation IDs.
    private var observationDiagnostics = ObservationConsistencyDiagnostics()
    private let observationLogger = Logger(subsystem: "com.orbitagent.controller", category: "ObservationConsistency")
    func bind(_ lease: TaskLease) throws {
        ownershipLock.lock(); defer { ownershipLock.unlock() }
        try lease.check()
        guard activeLease == nil || activeLease?.state == .retired else { throw RuntimeProcessError.alreadyRunning }
        activeLease = lease
        taskTools.resetCommandCapabilities()
        observationDiagnostics = ObservationConsistencyDiagnostics()
    }
    private func owns(_ lease: TaskLease) -> Bool {
        ownershipLock.lock(); defer { ownershipLock.unlock() }
        return activeLease === lease
    }

    init(
        displayService: DisplayService,
        accessibility: AccessibilityController,
        capture: ScreenCaptureService
    ) {
        self.displayService = displayService
        self.accessibility = accessibility
        self.capture = capture
    }

    func pauseActiveTool() {
        taskTools.pauseActiveCommand()
    }

    func resumeActiveTool() {
        taskTools.resumeActiveCommand()
    }

    func cancelActiveTool() {
        accessibility.cancelInputDelivery()
        taskTools.cancelActiveCommand()
    }

    func handleOwned(_ request: [String: Any], lease: TaskLease?) async -> [String: Any] {
        await TaskOwnership.$current.withValue(lease) { await handle(request) }
    }

    func handle(_ request: [String: Any]) async -> [String: Any] {
        await TaskOwnership.withCancellationWakeup { await handleRequest(request) }
    }

    private func handleRequest(_ request: [String: Any]) async -> [String: Any] {
        let requestID = request["request_id"] as? String ?? UUID().uuidString
        let lease = TaskOwnership.current
        do {
            guard let lease, owns(lease), lease.accepts(request["task_generation_id"] as? String) else { throw CancellationError() }
            guard let instructionRevision = Self.exactRevision(request["instruction_revision"]) else {
                throw BridgeError.invalidRequest("Missing or invalid task instruction revision")
            }
            guard let workingDocumentRevision = Self.exactRevision(request["working_document_revision"]) else {
                throw BridgeError.invalidRequest("Missing or invalid working-document revision")
            }
            let method = request["method"] as? String ?? ""
            if method != "bind_working_document" && method != "bind_task_target_choice" {
                try lease.validateInstructionRevision(instructionRevision)
                try lease.validateWorkingDocumentRevision(workingDocumentRevision,
                    allowDispatchedReceipt: method == "act")
            }
            return await TaskOwnership.$instructionRevision.withValue(instructionRevision) {
                await TaskOwnership.$workingDocumentRevision.withValue(workingDocumentRevision) {
                    await self.handleInstructionRevisionRequest(request, requestID: requestID, lease: lease,
                        instructionRevision: instructionRevision, workingDocumentRevision: workingDocumentRevision)
                }
            }
        } catch {
            let code = failureCode(for: error)
            return ["task_generation_id": lease?.id ?? "", "kind": "bridge_response", "request_id": requestID,
                    "ok": false, "error_code": code, "error": error.localizedDescription,
                    "instruction_revision": Self.exactRevision(request["instruction_revision"]) ?? 0,
                    "working_document_revision": Self.exactRevision(request["working_document_revision"]) ?? 0]
        }
    }

    private func handleInstructionRevisionRequest(_ request: [String: Any], requestID: String,
                                                   lease: TaskLease, instructionRevision: UInt64,
                                                   workingDocumentRevision: UInt64) async -> [String: Any] {
        var receiptToken: ActionReceiptStore.Token?
        var runtimePermit: ManagedRuntimePermit?
        var changeLensCandidate: [String: Any]?
        defer { withExtendedLifetime(runtimePermit) {} }
        var magnifierActionTitle: String?
        do {
            guard let method = request["method"] as? String else {
                throw BridgeError.invalidRequest("Missing bridge method")
            }
            // A target selection is a local binding update. It is safe to
            // accept while paused, but it must never resume the task. All
            // actual observations and actions still wait at the checkpoint.
            if method == "bind_task_target_choice" || method == "bind_working_document" {
                try TaskOwnership.check()
            } else {
                try await lease.checkpoint()
            }
            let params = request["params"] as? [String: Any] ?? [:]
            if method == "act", let root = lease.managedRuntimeRoot {
                runtimePermit = try ManagedRuntimePermit(root:root, repairing:false)
            }
            if LocalOperationBudget.current == nil {
                let seconds = try localBudgetSeconds(method: method, params: params)
                return await LocalOperationBudget.$current.withValue(LocalOperationBudget(seconds: seconds, phase: method)) {
                    await self.handleRequest(request)
                }
            }
            try LocalOperationBudget.check(method)
            if method == "bind_working_document" {
                let params = request["params"] as? [String: Any] ?? [:]
                guard let updateID = params["update_id"] as? String,
                      let uuid = UUID(uuidString: updateID), uuid.uuidString.lowercased() == updateID,
                      let bindingRevision = Self.exactRevision(params["binding_revision"]),
                      let requestBindingRevision = Self.exactRevision(request["working_document_revision"]),
                      bindingRevision == requestBindingRevision else {
                    throw BridgeError.invalidRequest("Malformed working-document update")
                }
                if lease.appliedWorkingDocumentRevision(id: updateID) == bindingRevision {
                    return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                            "ok": true, "result": ["applied": true,
                                "working_document": (accessibility.workingDocumentInfo(generationID: lease.id) as Any?) ?? NSNull()]]
                }
                guard lease.currentWorkingDocumentRevision + 1 == bindingRevision else {
                    throw WorkingDocumentUpdateError.stale
                }
                do {
                    let selectionID = params["selection_id"] as? String
                    let selectionScopeID = params["selection_scope_id"] as? String
                    let rawRemoveSelectionLimit = params["remove_selection_limit"]
                    let removeSelectionLimit: Bool
                    if let rawRemoveSelectionLimit {
                        guard let number = rawRemoveSelectionLimit as? NSNumber,
                              CFGetTypeID(number) == CFBooleanGetTypeID() else {
                            throw BridgeError.invalidRequest("Malformed working-selection removal")
                        }
                        removeSelectionLimit = number.boolValue
                    } else { removeSelectionLimit = false }
                    guard (selectionID.map { UUID(uuidString: $0)?.uuidString.lowercased() == $0 } ?? true),
                          (selectionScopeID.map { selectionID != nil && UUID(uuidString: $0)?.uuidString.lowercased() == $0 } ?? true),
                          !(removeSelectionLimit && (selectionID != nil || selectionScopeID != nil)) else {
                        throw BridgeError.invalidRequest("Malformed working-selection update")
                    }
                    let currentDocument = accessibility.workingDocumentInfo(generationID: lease.id)
                    if currentDocument?["selection_description"] is String,
                       !removeSelectionLimit,
                       (selectionID == nil || selectionScopeID == nil) {
                        lease.cancelWorkingDocumentUpdate(id: updateID)
                        return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                                "ok": true, "result": ["applied": false,
                                    "working_document": currentDocument as Any? ?? NSNull()]]
                    }
                    let binding = try accessibility.prepareWorkingDocumentBinding(selectionID: selectionID,
                        generationID: lease.id, revision: bindingRevision,
                        selectionScopeID: selectionScopeID, removeSelectionLimit: removeSelectionLimit)
                    try lease.applyWorkingDocumentUpdate(id: updateID, revision: bindingRevision) {
                        accessibility.installWorkingDocumentBinding(binding, generationID: lease.id)
                    }
                    return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                            "ok": true, "result": ["applied": true,
                                "working_document": (accessibility.workingDocumentInfo(generationID: lease.id) as Any?) ?? NSNull()]]
                } catch WorkingDocumentUpdateError.unavailable {
                    lease.cancelWorkingDocumentUpdate(id: updateID)
                    return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                            "ok": true, "result": ["applied": false,
                                "working_document": (accessibility.workingDocumentInfo(generationID: lease.id) as Any?) ?? NSNull()]]
                }
            }
            if method == "bind_task_target_choice" {
                guard Self.exactRevision(params["protocol_version"]) == UInt64(AgentTargetChoiceProtocol.version),
                      let choiceID = params["choice_id"] as? String,
                      UUID(uuidString: choiceID)?.uuidString.lowercased() == choiceID,
                      let candidateID = params["candidate_id"] as? String,
                      let bindingRevision = Self.exactRevision(params["binding_revision"]),
                      let scope = params["scope"] as? String,
                      ["source", "destination", "document"].contains(scope),
                      let reference = params["reference"] as? String,
                      !reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      reference.utf8.count <= 240,
                      let requirementID = params["requirement_id"] as? String,
                      requirementID.range(of: #"^r[1-9][0-9]{0,3}$"#, options: .regularExpression) != nil,
                      let label = params["label"] as? String, !label.isEmpty, label.utf8.count <= 160,
                      let detail = params["detail"] as? String, detail.utf8.count <= 480,
                      let candidate = params["candidate"] as? [String: Any],
                      let kind = candidate["kind"] as? String,
                      candidate["id"] == nil else {
                    throw BridgeError.invalidRequest("Malformed target choice binding")
                }
                let allowedKind = scope == "document" ? kind == "document" : ["file", "folder"].contains(kind)
                guard allowedKind else {
                    throw BridgeError.invalidRequest("Target candidate does not match its source, destination, or document scope")
                }
                if kind == "document" {
                    guard Set(candidate.keys) == Set(["kind", "selection_id"]),
                          candidate["selection_id"] as? String == candidateID,
                          UUID(uuidString: candidateID)?.uuidString.lowercased() == candidateID else {
                        throw BridgeError.invalidRequest("Malformed open-document candidate")
                    }
                } else {
                    guard Set(candidate.keys) == Set(["kind", "path", "identity"]),
                          let path = candidate["path"] as? String, path.hasPrefix("/"),
                          let identity = candidate["identity"] as? [String: Any],
                          Set(identity.keys) == Set(["device", "inode", "mode", "size", "mtime_ns"]) else {
                        throw BridgeError.invalidRequest("Malformed file or folder candidate")
                    }
                    _ = path
                }
                let alreadyApplied = lease.appliedTargetChoiceRevision(id: choiceID) == bindingRevision
                guard bindingRevision == lease.currentTargetBindingRevision + 1 || alreadyApplied else {
                    return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                            "ok": true, "result": ["applied": false]]
                }
                let bindingRecord: [String: Any] = [
                    "reference": reference, "requirement_id": requirementID, "scope": scope,
                    "candidate_id": candidateID, "kind": kind, "binding": candidate,
                    "binding_revision": bindingRevision,
                    "label": label,
                    "detail": detail
                ]
                let selectedDocument: [String: Any]?
                do {
                    selectedDocument = try lease.applyTargetChoice(id: choiceID, candidateID: candidateID,
                    instructionRevision: instructionRevision,
                    workingDocumentRevision: workingDocumentRevision,
                    revision: bindingRevision, bindingRecord: bindingRecord) { nextDocumentRevision in
                        if kind == "document" {
                            let selectionID = candidate["selection_id"] as? String
                            let nativeBinding = try accessibility.prepareWorkingDocumentBinding(
                                selectionID: selectionID, generationID: lease.id,
                                revision: nextDocumentRevision
                            )
                            guard let nativeBinding else { throw WorkingDocumentUpdateError.unavailable }
                            accessibility.installWorkingDocumentBinding(nativeBinding, generationID: lease.id)
                            let selectedDocument = accessibility.workingDocumentInfo(generationID: lease.id)
                            guard selectedDocument?["state"] as? String == "active" else {
                                throw WorkingDocumentUpdateError.unavailable
                            }
                            return selectedDocument
                        }
                        return nil
                    }
                } catch TargetChoiceError.stale {
                    return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                            "ok": true, "result": ["applied": false]]
                } catch WorkingDocumentUpdateError.unavailable {
                    return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                            "ok": true, "result": ["applied": false]]
                }
                var choiceResult: [String: Any] = ["applied": true]
                if let selectedDocument { choiceResult["working_document"] = selectedDocument }
                return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                        "ok": true, "result": choiceResult]
            }
            if method == "inspect_command" {
                guard let action = params["action"] as? [String: Any] else { throw BridgeError.invalidRequest("Missing command inspection payload") }
                try TaskOwnership.preflight(action: ["type": "inspect_command"], checks: [
                    .init(.selectionScope) { _ in
                        try self.accessibility.validateTaskToolWithinWorkingSelection(["type": "inspect_command"])
                    }
                ])
                let result = try await taskTools.inspectCommand(action: action)
                try TaskOwnership.check()
                return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                        "ok": true, "result": result]
            }
            if method == "completion_gate" {
                let workingDocument = accessibility.workingDocumentInfo(generationID: lease.id)
                if workingDocument?["state"] as? String == "needs_reselection" {
                    return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                            "ok": true, "result": ["accepted": false, "pending_correction": false,
                                "pending_working_document": false, "needs_working_document": true,
                                "needs_working_selection": false]]
                }
                if workingDocument?["selection_state"] as? String == "needs_reselection" {
                    return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                            "ok": true, "result": ["accepted": false, "pending_correction": false,
                                "pending_working_document": false, "needs_working_document": false,
                                "needs_working_selection": true]]
                }
                let gate = lease.claimCompletionGate(instructionRevision: instructionRevision)
                return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                        "ok": true, "result": ["accepted": gate.accepted,
                            "pending_correction": gate.pendingCorrection,
                            "pending_working_document": gate.pendingWorkingDocument,
                            "pending_target_choice": gate.pendingTargetChoice]]
            }
            if method == "wait_file_effect" {
                guard let input = params["check"] else { throw BridgeError.invalidRequest("Missing expected effect check") }
                let check = try ActionContract.validateOutcomeCheck(input)
                guard let path = check["path"] as? String else { throw BridgeError.invalidRequest("A local wait requires a file check") }
                let budget = try localWaitMilliseconds(params["timeout_ms"], maximum: 2000, defaultValue: 2000)
                let deadline = ProcessInfo.processInfo.systemUptime + LocalOperationBudget.allowance(Double(budget) / 1000)
                let signal = LocalChangeSignal(lease: lease)
                let source = await NativeChangeSubscription.file(TaskToolExecutor.expandedFileURL(path), signal: signal)
                var last: [String: Any] = [:]
                var digestProof = params["file_digest_proof"] as? [String: Any]
                let wait = try await LocalChangeWait.run(signal: signal, source: source, deadline: deadline, check: {
                    let currentProof = digestProof
                    digestProof = nil
                    last = try await self.taskTools.checkOutcome(check, fileDigestProof: currentProof)
                    return (last["checks"] as? [[String: Any]])?.first?["verified"] as? Bool == true
                })
                try TaskOwnership.check()
                if wait.reason == "resumed" {
                    // A readback completed across Pause/Resume cannot become
                    // current proof. Reconcile afresh; never replay the action.
                    last = ["requested_checks": [check], "checks": [["type": check["type"]!,
                        "path": TaskToolExecutor.expandedFileURL(path).path, "verified": false,
                        "outcome": "delivered_unconfirmed", "verification_scope": check["type"]!]],
                        "outcome": "delivered_unconfirmed", "verified": false, "verification_scope": "requested_outcomes"]
                }
                last = try ActionContract.validateCheckBatch(last.merging(["local_wait": wait.dictionary]) { _, new in new })
                return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                        "ok": true, "result": last]
            }
            // Lookup and replay never require a connected display or a current
            // element map, and never dispatch the original operation again.
            if method == "action_receipt" {
                let id = try ActionReceiptStore.validateID(params["action_id"] as? String)
                let receipt = try ActionContract.validateNativeReceipt(lease.actionReceipts.lookup(id), actionID: id)
                return ["task_generation_id": lease.id, "kind": "bridge_response",
                        "request_id": requestID, "ok": true, "result": receipt]
            }
            if method == "check_effect" {
                guard let check = params["check"] else { throw BridgeError.invalidRequest("Missing expected effect check") }
                let result = try await taskTools.checkOutcome(check, fileDigestProof: params["file_digest_proof"] as? [String: Any])
                try TaskOwnership.check()
                return ["task_generation_id": lease.id, "kind": "bridge_response", "request_id": requestID,
                        "ok": true, "result": result]
            }
            var validatedAction: [String: Any]?
            if method == "act" {
                guard let input = params["action"] as? [String: Any] else {
                    throw BridgeError.invalidRequest("Missing action payload")
                }
                let action = try ActionContract.validate(input)
                switch action["type"] as? String {
                case "press": magnifierActionTitle = "Pressed"
                case "click": magnifierActionTitle = "Clicked"
                case "double_click": magnifierActionTitle = "Double-clicked"
                case "scroll": magnifierActionTitle = "Scrolled"
                default: magnifierActionTitle = nil
                }
                let id = try ActionReceiptStore.validateID(params["action_id"] as? String)
                var identity = params
                identity.removeValue(forKey: "action_id")
                identity.removeValue(forKey: "local_budget_ms")
                identity["action"] = action
                identity["instruction_revision"] = instructionRevision
                identity["working_document_revision"] = workingDocumentRevision
                switch try lease.commit({ try lease.actionReceipts.begin(id: id, payload: identity) }) {
                case .existing(let receipt):
                    return try receiptResponse(receipt, requestID: requestID, generation: lease.id)
                case .new(let token): receiptToken = token
                }
                validatedAction = action
            }
            let display = try targetDisplay(from: params)
            let result: [String: Any]

            switch method {
            case "wait_for_change":
                let budget = try localWaitMilliseconds(params["timeout_ms"], maximum: 500, defaultValue: 500)
                let delay = try localWaitMilliseconds(params["minimum_delay_ms"], maximum: 300, defaultValue: 50, allowZero: true)
                let deadline = ProcessInfo.processInfo.systemUptime + LocalOperationBudget.allowance(Double(budget) / 1000)
                let target = try accessibility.localChangeTarget(params)
                let signal = LocalChangeSignal(lease: lease)
                let source = await NativeChangeSubscription.accessibility(pid: target.pid, elements: target.elements, signal: signal, deadline: deadline)
                let wait = try await LocalChangeWait.run(signal: signal, source: source, deadline: deadline,
                    minimumDelay: Double(delay) / 1000, check: { try target.check() })
                result = wait.dictionary

            case "observe":
                let inspectionPID = try ControlEvidencePolicy.inspectionPID(params["evidence_inspection_pid"])
                // The visual pointer is an action-only indicator. Hide it
                // before every screenshot so an idle cursor never obscures
                // page text or becomes part of the model's visual context.
                accessibility.hideAgentCursor()
                try accessibility.invalidateObservation()
                try lease.bindScreenText(nil)
                let budget: Double
                if let supplied = params["consistency_budget_ms"] {
                    guard let number = supplied as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                          number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
                          (1...5000).contains(number.intValue) else {
                        throw BridgeError.invalidRequest("consistency_budget_ms must be an integer from 1 to 5000")
                    }
                    budget = number.doubleValue / 1000
                } else { budget = 5 }
                let keywords: [String]
                if let supplied = params["observation_keywords"] {
                    guard let values = supplied as? [String], values.count <= 48,
                          values.allSatisfy({ !$0.isEmpty && $0.count <= 64 && $0.allSatisfy({ $0.isLetter || $0.isNumber }) }) else {
                        throw BridgeError.invalidRequest("observation_keywords must be at most 48 bounded words")
                    }
                    keywords = values
                } else { keywords = [] }
                var observationDisplay = display
                var encodedScreen: CapturedScreen?
                var recognitionDeadline = ProcessInfo.processInfo.systemUptime
                var screenText = ScreenTextSnapshot()
                var textMetadata: [String: Any] = [:]
                let (accepted, acceptedFrame) = try await ObservationConsistency.collect(
                    budget: LocalOperationBudget.allowance(budget),
                    checkpoint: { try await TaskOwnership.checkpoint() },
                    suspensionRevision: { lease.suspensionRevision },
                    scene: {
                        let current = try self.targetDisplay(from: params)
                        return try self.accessibility.observationScene(on: current)
                    },
                    stage: { remaining in
                        try LocalOperationBudget.check("accessibility_collection")
                        observationDisplay = try self.targetDisplay(from: params)
                        recognitionDeadline = ProcessInfo.processInfo.systemUptime + remaining
                        let staged = try self.accessibility.stageSnapshot(on: observationDisplay, keywords: keywords, budget: remaining, forceFreshTopology: false)
                        return staged
                    },
                    stageAfter: { remaining in
                        try self.accessibility.stageSnapshot(on: self.targetDisplay(from: params),
                            keywords: keywords, budget: remaining, forceFreshTopology: true)
                    },
                    signature: { $0.consistencySignature },
                    capture: { refresh in
                        try LocalOperationBudget.check("capture_acquisition")
                        return try await self.capture.acquire(display: observationDisplay, forceRefresh: refresh)
                    },
                    discard: { frame in
                        if let encoded = encodedScreen, encoded.frameID == frame.id {
                            lease.discardArtifact(encoded.url); encodedScreen = nil
                        }
                    },
                    prepare: { candidate, frame, pairedScene in
                        try LocalOperationBudget.check("text_recognition")
                        screenText = try await LocalTextRecognition.supplement(image: frame.image,
                            coordinates: frame.coordinates, snapshot: candidate.snapshot, scene: pairedScene,
                            keywords: keywords, budget: recognitionDeadline - ProcessInfo.processInfo.systemUptime,
                            inspectionPID: inspectionPID)
                        try LocalOperationBudget.check("capture_encoding")
                        encodedScreen = try await self.capture.encode(frame)
                    },
                    publish: { candidate in
                        guard let encoded = encodedScreen else { throw ScreenCoordinateError.invalidGeometry }
                        let coordinates = encoded.coordinates
                        let metadata = try screenText.metadata(revision: candidate.snapshot.revision, coordinates: coordinates)
                        // Text evidence, AX IDs and image coordinates become
                        // authoritative together, under the same epoch check.
                        try lease.commit {
                            try candidate.publish()
                            try self.accessibility.bindCoordinates(coordinates, revision: candidate.snapshot.revision,
                                on: observationDisplay, screenshotURL: encoded.url)
                            try lease.bindScreenText(screenText, revision: candidate.snapshot.revision)
                        }
                        textMetadata = metadata
                    },
                    report: { summary in
                        let rejected = summary.rejected.sorted { $0.key < $1.key }
                            .map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
                        self.observationLogger.debug("Capture attempts: \(summary.attempts), rejected: \(rejected, privacy: .public), elapsed seconds: \(summary.elapsedSeconds)")
                        self.ownershipLock.withLock {
                            self.observationDiagnostics.attempts += summary.attempts
                            self.observationDiagnostics.elapsedSeconds += summary.elapsedSeconds
                            for (reason, count) in summary.rejected {
                                self.observationDiagnostics.rejected[reason, default: 0] += count
                            }
                        }
                    })
                guard let encoded = encodedScreen, encoded.frameID == acceptedFrame.id else {
                    if let encoded = encodedScreen { lease.discardArtifact(encoded.url) }
                    throw ScreenCoordinateError.invalidGeometry
                }
                let screenshotURL = encoded.url
                let coordinates = acceptedFrame.coordinates
                let snapshot = accepted.snapshot
                try TaskOwnership.check()
                let expansion = snapshot.completeness["local_expansion"] as? [String: Int] ?? [:]
                let gaps = snapshot.completeness["reason_counts"] as? [String: Int] ?? [:]
                observationLogger.debug("Collected controls: \(snapshot.elements.count), gap scopes: \(gaps.values.reduce(0, +)), expanded subtrees: \(expansion["subtrees_attempted", default: 0]), read retries: \(expansion["read_retries", default: 0])")
                observationLogger.debug("Local text candidates: \(screenText.targets.count), detail crops: \(screenText.crops.count)")
                result = [
                    "task_generation_id": lease.id,
                    "local_change_notifications": true,
                    "command_capability_version": CommandCapabilities.version,
                    "observation_revision": snapshot.revision,
                    "screenshot_path": screenshotURL.path,
                    "display": displayDictionary(observationDisplay),
                    "coordinate_mapping": coordinates.metadata(revision: snapshot.revision),
                    "applications": snapshot.applications,
                    "result_destinations": snapshot.resultDestinations,
                    "save_panel_destinations": snapshot.savePanelDestinations,
                    "installed_applications": snapshot.installedApplications,
                    "working_document_candidates": self.accessibility.workingDocumentCandidates(on: observationDisplay).map { candidate in
                        var row: [String: Any] = ["selection_id": candidate.selectionID, "kind": "document",
                                                  "title": candidate.title, "application": candidate.applicationName]
                        if let location = candidate.location { row["location"] = location }
                        return row
                    },
                    "system_context": snapshot.systemContext,
                    "elements": snapshot.elements,
                    "working_document": snapshot.workingDocument ?? NSNull(),
                    "observation_completeness": snapshot.completeness,
                    "text_recognition": textMetadata,
                    "agent_tools": [
                        "read_file": "Read a text or binary file by path; binary content is returned as base64.",
                        "write_file": "Create, overwrite, or append a file by path.",
                        "run_command": "Run literal argv or syntax-checked zsh source in a validated working directory; verify requested file/output checks. Exit zero alone proves execution only.",
                        "browser_control": "Navigate Safari, Chrome, or another browser to a URL/search, then control the rendered page through visible Accessibility actions.",
                        "app_automation": "Launch and control installed apps through visible Accessibility actions."
                    ],
                    "controller_protected": true,
                    "coordinate_space": "Actions use 0…1000 over the FULL display, x right/y down. Image pixels use coordinate_mapping.image_to_global; never use pixel values as action coordinates.",
                    "agent_cursor": "The blue TaskPilot pointer appears only during a validated pointer action on this display; it is not a clickable UI element"
                ]

            case "recheck":
                guard let action = params["action"] as? [String: Any] else {
                    throw BridgeError.invalidRequest("Missing readback payload")
                }
                result = try ActionContract.validateNativeReadback(try await taskTools.recheck(
                    action: action, fileDigestProof: params["file_digest_proof"] as? [String: Any]), action: action)

            case "act":
                guard Self.exactRevision(params["native_action_policy_version"]) == UInt64(NativeActionBoundaryPolicy.version) else {
                    throw BridgeError.invalidRequest("TaskPilot native action policy versions do not match; rebuild the bundled components together")
                }
                let action = validatedAction!
                let kind = ActionKind(rawValue: action["type"] as! String)!
                let rawSaveExportPermission = params["working_selection_save_export_allowed"]
                let allowWorkingSelectionSaveExport: Bool
                if let rawSaveExportPermission {
                    guard let number = rawSaveExportPermission as? NSNumber,
                          CFGetTypeID(number) == CFBooleanGetTypeID() else {
                        throw BridgeError.invalidRequest("working_selection_save_export_allowed must be a boolean")
                    }
                    allowWorkingSelectionSaveExport = number.boolValue
                } else { allowWorkingSelectionSaveExport = false }
                if params["private_input"] as? Bool == true { accessibility.clearActionMagnifier() }
                let rawIntendedTarget = params["intended_target"]
                let intendedTarget = rawIntendedTarget as? String
                guard let targetBindingRevision = Self.exactRevision(params["target_binding_revision"]),
                      let targetBindings = params["target_bindings"] as? [[String: Any]],
                      let targetRequirementIDs = params["target_requirement_ids"] as? [String],
                      targetRequirementIDs.count <= 32,
                      Set(targetRequirementIDs).count == targetRequirementIDs.count,
                      targetRequirementIDs.allSatisfy({ $0.range(of: #"^r[1-9][0-9]{0,3}$"#, options: .regularExpression) != nil }),
                      (rawIntendedTarget == nil || rawIntendedTarget is NSNull ||
                       (intendedTarget?.utf8.count ?? Int.max) <= 240) else {
                    throw TargetChoiceError.superseded
                }
                let boundaryCheck: ([String: Any], [StopBoundaryRecord]) throws -> Void = { action, boundaries in
                    try self.accessibility.validateStopBoundary(action: action, on: display, boundaries: boundaries)
                }
                let targetChoiceCheck: ([String: Any]) throws -> Void = { action in
                    try lease.validateTargetBindings(revision: targetBindingRevision,
                        supplied: targetBindings, action: action,
                        requirementIDs: targetRequirementIDs, intendedTarget: intendedTarget)
                }
                let documentBindingCheck: ([String: Any]) throws -> Void = { action in
                    guard kind.owner == .desktop else { return }
                    try self.accessibility.validateActionDocumentBinding(action, on: display)
                }
                let selectionScopeCheck: ([String: Any]) throws -> Void = { action in
                    if kind.owner == .task_tool {
                        try self.accessibility.validateTaskToolWithinWorkingSelection(action)
                    } else if kind.owner == .desktop {
                        try self.accessibility.validateActionSelectionScope(action, on: display)
                    }
                }
                let resolvedTargetCheck: ([String: Any]) throws -> NativeActionBoundaryPolicy.ResolvedTarget? = { action in
                    guard kind.owner == .desktop else { return nil }
                    return try self.accessibility.resolveNativeActionTarget(action, on: display)
                }
                result = try await TaskOwnership.$allowWorkingSelectionSaveExport.withValue(allowWorkingSelectionSaveExport) {
                try await TaskOwnership.$actionReceipt.withValue(receiptToken) {
                    try await TaskOwnership.$stopBoundaryPreflight.withValue(boundaryCheck) {
                    try await TaskOwnership.$targetChoicePreflight.withValue(targetChoiceCheck) {
                    try await TaskOwnership.$targetBindingRevision.withValue(targetBindingRevision) {
                    try await TaskOwnership.$targetBindings.withValue(targetBindings) {
                    try await TaskOwnership.$documentBindingPreflight.withValue(documentBindingCheck) {
                    try await TaskOwnership.$selectionScopePreflight.withValue(selectionScopeCheck) {
                    try await TaskOwnership.$resolvedTargetPreflight.withValue(resolvedTargetCheck) {
                    // read_file is intentionally side-effect free and has no
                    // native mutation commit. Evaluate its constraints here
                    // without dispatching the receipt; every mutating route
                    // evaluates again inside TaskOwnership.commit immediately
                    // before delivery.
                    if kind == .read_file { try TaskOwnership.preflightAction() }
                    if kind.owner == .task_tool {
                        let result = try await taskTools.perform(action: action,
                            commandBindingID: params["command_inspection_id"] as? String,
                            targetRequirementIDs: targetRequirementIDs)
                        if let actionID = receiptToken?.id {
                            changeLensCandidate = taskTools.takeChangeLensCandidate(actionID: actionID)
                        }
                        return result
                    } else {
                        guard kind.owner == .desktop else {
                            throw BridgeError.invalidRequest("Runtime-local actions cannot be dispatched to the native bridge")
                        }
                        try accessibility.validateObservation(params["observation_revision"] as? String)
                        try accessibility.validateCoordinates(on: display)
                        return try await accessibility.performStructured(action: action, on: display,
                            privateInput: params["private_input"] as? Bool == true,
                            verifyScreenshotTarget: {
                                try await self.verifyTextTarget(action, display: display, lease: lease,
                                    revision: params["observation_revision"] as? String ?? "")
                            })
                    }
                    }
                    }
                    }
                    }
                    }
                    }
                }
                }
                }
                try LocalOperationBudget.check()
                try receiptToken?.complete(result)
                if let title = magnifierActionTitle, let receiptToken {
                    accessibility.finishActionMagnifier(actionID: receiptToken.id, generationID: lease.id,
                                                        state: .delivered(title))
                }

            default:
                throw BridgeError.invalidRequest("Unknown bridge method: \(method)")
            }
            try TaskOwnership.check()
            if let receiptToken {
                var response = try receiptResponse(receiptToken.receipt, requestID: requestID, generation: lease.id)
                if response["ok"] as? Bool == true, let changeLensCandidate {
                    response["change_lens_candidate"] = changeLensCandidate
                }
                return response
            }
            return [
                "task_generation_id": lease.id,
                "kind": "bridge_response",
                "request_id": requestID,
                "ok": true,
                "result": result
            ]
        } catch {
            if let actionID = receiptToken?.id { _ = taskTools.takeChangeLensCandidate(actionID: actionID) }
            let code = failureCode(for: error)
            receiptToken?.fail(error, code: code)
            if let title = magnifierActionTitle, let receiptToken {
                let receiptState = receiptToken.receipt["state"] as? String
                let presentation: AgentActionMagnifierState
                switch receiptState {
                case "unconfirmed", "dispatched": presentation = .uncertain
                case "confirmed": presentation = .delivered(title)
                default: presentation = .rejected
                }
                accessibility.finishActionMagnifier(actionID: receiptToken.id, generationID: lease.id,
                                                    state: presentation)
            }
            // Cancellation must remain a stop even if an acknowledged result
            // raced with revocation. The receipt still retains that result.
            if let receiptToken, code != "cancelled" {
                if let response = try? receiptResponse(receiptToken.receipt, requestID: requestID, generation: lease.id) { return response }
            }
            return [
                "task_generation_id": lease.id,
                "kind": "bridge_response",
                "request_id": requestID,
                "instruction_revision": instructionRevision,
                "ok": false
            ].merging(ActionContract.nativeFailure(error, code: code,
                outcome: receiptToken?.receipt["state"] as? String == "unconfirmed" || code == "delivery_uncertain" || (error as? BoundFileOperation.Conflict)?.delivered == true ? "delivered_unconfirmed" : "rejected")) { _, new in new }
        }
    }

    private func failureCode(for error: Error) -> String {
        if let boundary = error as? StopBoundaryViolation { return boundary.code }
        if error is ManagedRuntimeGateError { return "runtime_recovering" }
        if error is LocalOperationBudget.Exhausted { return "local_budget_exhausted" }
        if error is ActionContract.NativeProtocolError { return "protocol_error" }
        if error is CancellationError { return "cancelled" }
        if error is ObservationConsistencyError { return "observation_unstable" }
        if error is ActionContract.ValidationError { return "invalid_action" }
        if error is WorkingDocumentUpdateError { return "working_document_superseded" }
        if error is TaskInstructionCorrectionError { return "instruction_superseded" }
        if let choice = error as? TargetChoiceError { return choice.code }
        if let receipt = error as? ActionReceiptStore.ReceiptError { return receipt.code }
        if let accessibility = error as? AccessibilityActionError { return accessibility.code }
        if let taskTool = error as? TaskToolError { return taskTool.code }
        if error is BoundFileOperation.Conflict { return "file_conflict" }
        return "action_rejected"
    }

    private static func exactRevision(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0,
              number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
        return UInt64(number.stringValue)
    }

    private func verifyTextTarget(_ action: [String: Any], display: DisplayDescriptor, lease: TaskLease,
                                  revision: String) async throws -> (() throws -> Void)? {
        guard action["element_id"] == nil, ["click", "double_click"].contains(action["type"] as? String ?? ""),
              let x = action["x"] as? NSNumber, let y = action["y"] as? NSNumber, let pid = action["pid"] as? Int,
              let text = try lease.screenTextSnapshot(revision: revision) else { return nil }
        let point = try ScreenCoordinateMapping.displayOnly(display).eventPoint(fromNormalized:
            CGPoint(x: x.doubleValue, y: y.doubleValue))
        guard let target = try text.target(at: point, pid: pid) else { return nil }
        let suspension = lease.suspensionRevision
        try accessibility.validateTextPointer(action: action, on: display)
        let scene = try accessibility.observationScene(on: display)
        guard LocalTextRecognition.windows(scene: scene).contains(target.window) else {
            throw AccessibilityActionError.staleObservation
        }
        // Read-only text reconciliation needs pixels, not a PNG artifact.
        let captured = try await capture.acquire(display: display, forceRefresh: true)
        let region = target.match.frame.insetBy(dx: -40, dy: -25).intersection(target.window.frame).intersection(display.frame)
        guard let (image, mapping) = try LocalTextRecognition.crop(captured.image, coordinates: captured.coordinates, frame: region) else {
            throw AccessibilityActionError.staleObservation
        }
        let matches: [ScreenTextMatch]
        do { matches = try await LocalTextRecognition.recognize(image, mapping, 1) }
        catch { try TaskOwnership.check(); throw AccessibilityActionError.staleObservation }
        try LocalTextRecognition.validate(target, matches: matches, point: point)
        guard suspension == lease.suspensionRevision, try accessibility.observationScene(on: display) == scene else {
            throw AccessibilityActionError.staleObservation
        }
        return { [self] in
            try lease.check()
            try accessibility.validateObservation(revision)
            guard suspension == lease.suspensionRevision, try accessibility.observationScene(on: display) == scene else {
                throw AccessibilityActionError.staleObservation
            }
            try accessibility.validateTextPointer(action: action, on: display)
        }
    }

    private func receiptResponse(_ receipt: [String: Any], requestID: String, generation: String) throws -> [String: Any] {
        try ActionContract.validateNativeReceipt(receipt)
        var response: [String: Any] = ["task_generation_id": generation, "kind": "bridge_response", "request_id": requestID,
                                     "action_receipt": receipt.filter { ["action_id", "state", "terminal"].contains($0.key) }]
        if let result = receipt["result"] as? [String: Any] {
            response["ok"] = true; response["result"] = result
        } else {
            response["ok"] = false
            if receipt["terminal"] as! Bool {
                response.merge(receipt.filter { ActionContract.nativeErrorFields.contains($0.key) }) { _, new in new }
            } else {
                response.merge(ActionContract.nativeFailure(BridgeError.invalidRequest("The action is still pending; inspect its receipt before further work"),
                    code: "action_pending", outcome: "dispatched")) { _, new in new }
            }
        }
        return response
    }

    private func targetDisplay(from params: [String: Any]) throws -> DisplayDescriptor {
        let displays = displayService.displays()
        if let number = params["display_id"] as? NSNumber,
           let display = displays.first(where: { $0.id == number.uint32Value }) {
            return accessibility.resolvedTaskDisplay(
                preferred: display,
                availableDisplays: displays
            )
        }
        if let id = params["display_id"] as? UInt32,
           let display = displays.first(where: { $0.id == id }) {
            return accessibility.resolvedTaskDisplay(
                preferred: display,
                availableDisplays: displays
            )
        }
        guard let display = displayService.agentDisplay() else {
            throw BridgeError.displayMissing
        }
        return accessibility.resolvedTaskDisplay(
            preferred: display,
            availableDisplays: displays
        )
    }

    private func localBudgetSeconds(method: String, params: [String: Any]) throws -> TimeInterval {
        let limits: [String: TimeInterval] = ["act": 30, "observe": 8]
        // Scene consistency still has a five-second window. Leave room to
        // prepare and encode the accepted frame before replying.
        var limit = limits[method] ?? 5
        if method == "act", let action = params["action"] as? [String: Any], action["type"] as? String == "run_command" {
            let validated = try ActionContract.validate(action)
            limit += (validated["timeout_seconds"] as? NSNumber)?.doubleValue ?? (ActionContract.defaultValue(.run_command, "timeout_seconds") as! NSNumber).doubleValue
        }
        if let supplied = params["local_budget_ms"] {
            guard let number = supplied as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
                  number.doubleValue > 0, number.doubleValue <= 3_600_000 else {
                throw BridgeError.invalidRequest("local_budget_ms must be an integer from 1 to 3600000")
            }
            limit = min(limit, number.doubleValue / 1000)
        }
        return limit
    }

    private func localWaitMilliseconds(_ input: Any?, maximum: Int, defaultValue: Int, allowZero: Bool = false) throws -> Int {
        guard let input else { return defaultValue }
        guard let number = input as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue,
              ((allowZero ? 0 : 1)...maximum).contains(number.intValue) else {
            throw BridgeError.invalidRequest("Local wait milliseconds must be an integer from \(allowZero ? 0 : 1) to \(maximum)")
        }
        return number.intValue
    }

    private func displayDictionary(_ display: DisplayDescriptor) -> [String: Any] {
        [
            "id": display.id,
            "name": display.name,
            "x": display.x,
            "y": display.y,
            "width": display.width,
            "height": display.height,
            "is_main": display.isMain
        ]
    }
}

private enum BridgeError: LocalizedError {
    case invalidRequest(String)
    case displayMissing

    var errorDescription: String? {
        switch self {
        case .invalidRequest(let message): return message
        case .displayMissing: return "The agent screen disconnected"
        }
    }
}
