import Foundation

@MainActor
enum BatchLogArchiveRegression {
    static func run(in root: URL) async throws {
        let directory = root.appendingPathComponent("batch-archive")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("kubectl-batch-archive.py")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let fixturePhase = directory.appendingPathComponent("phase")
        let stampURL = directory.appendingPathComponent("created")
        let phase: (String) throws -> Void = { try $0.write(to: fixturePhase, atomically: true, encoding: .utf8) }
        let stamp = Date().addingTimeInterval(2).formatted(.iso8601)
        try stamp.write(to: stampURL, atomically: true, encoding: .utf8)
        try phase("initial")

        let environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                           "BATCH_ARCHIVE_FIXTURE": directory.path, "KUBECONFIG": directory.appendingPathComponent("fake").path]
        let context = KubernetesContext(name: "archive-fixture", context: .init(cluster: "cluster", user: "reader", namespace: "batch"))
        let connection = DesktopConnection(context: context, executable: executable.path, environment: environment)
        let namespace = DesktopNamespace.named("batch")
        let cron = DesktopResourceReference(kind: .cronjobs, name: "nightly", namespace: "batch", uid: "cron-1")
        let archive = BatchLogArchive(directory: directory)
        defer { archive.stop() }
        guard let job = DesktopResourceRow(kind: .jobs, object: ["metadata": [
            "uid": "manual-1", "name": "nightly-manual", "namespace": "batch", "creationTimestamp": stamp
        ]]) else { throw DesktopReadError("Cannot make manual Job fixture") }

        // Manual Job creation registers even when the CronJob has no subscription.
        archive.registerManualJob(job, cron: cron, connection: connection)
        try await until("initial Pod stdout") {
            archive.run(for: job.reference, connection: connection)?.streams.contains { $0.podUID == "pod-1" && $0.bytes > 0 } == true
        }
        try phase("retry")
        try await until("Job retry uses a second Pod") {
            archive.run(for: job.reference, connection: connection)?.streams.contains { $0.podUID == "pod-2" && $0.bytes > 0 } == true
        }
        try phase("loss")
        try await until("unreachable node retains captured output and marks it partial") {
            archive.run(for: job.reference, connection: connection)?.streams.contains {
                $0.podUID == "pod-2" && $0.bytes > 0 && $0.state == .interrupted
            } == true
        }

        try phase("removed")
        try await until("reaped Job reaches final archival state", seconds: 25) {
            archive.run(for: job.reference, connection: connection)?.ended != nil
        }
        let offline = BatchLogArchive(directory: directory)
        let restored = offline.runs(scope: connection.environmentScope, namespace: namespace)
        guard restored.count == 1, let run = restored.first, run.manual, run.removed == true, run.streams.count == 2,
              run.preferredStream?.podUID == "pod-2",
              let first = run.streams.first(where: { $0.podUID == "pod-1" }),
              let retry = run.streams.first(where: { $0.podUID == "pod-2" }), retry.podWasRemoved else {
            throw DesktopReadError("Offline archives must retain both Pod attempts")
        }
        let before = offline.bytes
        let preview = offline.policyPreview(days: 7, capacityMiB: 0)
        guard preview.removable == 1, preview.reclaimed == before, preview.remaining == 0, offline.bytes == before,
              preview.removable == offline.cleanupCount(days: 7, capacityMiB: 0) else {
            throw DesktopReadError("Policy preview must estimate without deleting any logs")
        }
        offline.pin(run.id)
        let pinned = offline.policyPreview(days: 7, capacityMiB: 0)
        offline.pin(run.id)
        guard pinned.pinned == 1, pinned.removable == 0, pinned.remaining == before else {
            throw DesktopReadError("Policy preview must preserve pinned logs")
        }
        let firstText = try offline.text(run: run.id, stream: first.id)
        let retryText = try offline.text(run: run.id, stream: retry.id)
        guard first.bytes > 512 * 1024, firstText.contains("payload 0000"), firstText.contains("payload 3099"),
              firstText.components(separatedBy: "first attempt output").count == 2, !firstText.contains("retry output"),
              retryText.contains("retry output before shutdown"), !retryText.contains("first attempt"),
              offline.runs(scope: connection.environmentScope, namespace: .named("other")).isEmpty else {
            throw DesktopReadError("The local browser did not return the original streams in their own scope")
        }
        try verifyReadPermissions(offline, run: run.id, stream: first.id)

        archive.setTracking(true, cron: cron, connection: connection)
        try Date().addingTimeInterval(2).formatted(.iso8601).write(to: stampURL, atomically: true, encoding: .utf8)
        try phase("scheduled")
        try await until("CronJob matches subscribed UID and records short terminated containers and previous instances") {
            archive.history(for: cron, connection: connection).first(where: { $0.jobUID == "scheduled-1" })?.streams
                .filter { $0.state == .complete && $0.bytes > 0 }.count == 2
        }
        let history = archive.history(for: cron, connection: connection)
        guard Set(history.map(\.jobUID)) == ["manual-1", "scheduled-1"] else {
            throw DesktopReadError("A historical or foreign CronJob run was included")
        }
        archive.setTracking(false, cron: cron, connection: connection)
        guard !archive.tracks(cron, connection: connection),
              archive.history(for: cron, connection: connection).count == 2 else {
            throw DesktopReadError("Stopping tracking must preserve captured runs")
        }
        print("PASS batch archive: manual trigger, retry Pod, node loss, Job reap, offline reload, CronJob opt-in and previous instance")
    }

    private static func verifyReadPermissions(_ archive: BatchLogArchive, run: UUID, stream: UUID) throws {
        guard getuid() != 0 else { return }
        let store = archive.file(run: run, stream: stream).deletingLastPathComponent().deletingLastPathComponent()
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.path) }
        let blocked = BatchLogArchive(directory: store.deletingLastPathComponent())
        guard !blocked.canArchive, blocked.issueIsPermissionDenied else {
            throw DesktopReadError("An unreadable archive index must be reported as a permission error")
        }
        do {
            _ = try archive.text(run: run, stream: stream)
        } catch {
            let bridged = error as NSError
            let permissionCodes = [CocoaError.fileReadNoPermission.rawValue, CocoaError.fileWriteNoPermission.rawValue]
            guard bridged.domain == NSCocoaErrorDomain, permissionCodes.contains(bridged.code) else {
                throw error
            }
            return
        }
        throw DesktopReadError("An unreadable saved stream must report a permission error")
    }

    static func runOnKind(in root: URL) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let config = environment["LEODECK_ARCHIVE_KIND_CONFIG"],
              let cluster = environment["LEODECK_ARCHIVE_KIND_CLUSTER"], cluster.hasPrefix("leo-archive-test-"),
              let docker = environment["LEODECK_ARCHIVE_KIND_DOCKER"],
              let executable = environment["LEODECK_ARCHIVE_KIND_KUBECTL"] else {
            throw DesktopReadError("An isolated leo-archive-test kind cluster is required")
        }
        let directory = root.appendingPathComponent("archive-kind")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let wrapper = directory.appendingPathComponent("kubectl")
        let cache = directory.appendingPathComponent("cache").path
        try Data("#!/bin/sh\nexec \(Shell.quote(executable)) --cache-dir=\(Shell.quote(cache)) \"$@\"\n".utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)

        let namespace = "archive-test"
        let worker = cluster + "-worker"
        let scope = DesktopNamespace.named(namespace)
        var preferences = Preferences()
        preferences.kubeconfig = config
        preferences.kubectlExecutable = wrapper.path
        preferences.contextName = "kind-" + cluster
        let files = EnvironmentFiles(directory: directory)
        try files.save(preferences)
        let model = WorkbenchModel(files: files)
        await model.refresh()
        guard let context = model.activeContext, context.name == "kind-" + cluster,
              let connection = model.connection(for: context) else {
            throw DesktopReadError("Could not open the isolated archive test context")
        }

        func kubectl(_ arguments: [String], _ input: String? = nil, timeout: TimeInterval = 20) async throws {
            try await call(connection.command(arguments, namespace: scope.listArguments), input: input, timeout: timeout)
        }

        try await kubectl(["create", "namespace", namespace])
        try await kubectl(["apply", "-f", "-"], """
        apiVersion: batch/v1
        kind: CronJob
        metadata:
          name: nightly
        spec:
          schedule: "0 0 * * *"
          suspend: true
          jobTemplate:
            spec:
              backoffLimit: 3
              template:
                spec:
                  nodeSelector:
                    kubernetes.io/hostname: \(worker)
                  restartPolicy: Never
                  containers:
                  - name: worker
                    image: busybox:1.37.0
                    imagePullPolicy: Never
                    command: ["/bin/sh", "-c", "trap 'exit 1' TERM; echo archive-proof:$HOSTNAME; while :; do sleep 1; done"]
        """)
        let cron = try await DesktopResourceReader.row(.init(kind: .cronjobs, name: "nightly", namespace: namespace, uid: nil), in: connection)
        let target = MaintenanceTarget(connection: connection, resource: cron.reference)
        let request = ResourceMutationRequest(action: .triggerCronJob, target: target, workspaceNamespace: scope)
        let preview = try await ResourceMutations.prepare(request)
        let archive = model.batchLogArchive
        _ = try await ResourceMutations.execute(request, preview: preview, review: nil, onCreatedJob: { job, source in
            archive.registerManualJob(job, cron: source.resource, connection: source.connection)
        }, validate: {})
        defer { archive.stop() }
        try await until("real manual Job start", seconds: 40) {
            archive.runs(scope: connection.environmentScope, namespace: scope).first?.streams.contains { $0.bytes > 0 } == true
        }
        guard let firstRun = archive.runs(scope: connection.environmentScope, namespace: scope).first, firstRun.manual,
              let first = firstRun.streams.first(where: { $0.bytes > 0 }) else {
            throw DesktopReadError("Manual Job did not produce a local log")
        }
        try await kubectl(["exec", "pod/" + first.pod, "--", "/bin/sh", "-c", "kill -TERM 1"])
        try await until("real retry Pod", seconds: 50) {
            archive.run(firstRun.id)?.streams.filter { $0.bytes > 0 }.count == 2
        }
        guard let second = archive.run(firstRun.id)?.streams.first(where: { $0.podUID != first.podUID && $0.bytes > 0 }) else {
            throw DesktopReadError("No second Pod attempt was saved")
        }
        let dockerEnvironment = ProcessInfo.processInfo.environment
        let label = try await call(Command(executable: docker, arguments: ["inspect", "--format",
            "{{index .Config.Labels \"io.x-k8s.kind.cluster\"}}", worker], environment: dockerEnvironment))
        guard label == cluster else { throw DesktopReadError("Worker is outside the disposable kind cluster") }
        try await call(Command(executable: docker, arguments: ["stop", "-t", "1", worker], environment: dockerEnvironment))
        try await kubectl(["delete", "job/" + firstRun.name, "--cascade=orphan", "--wait=false"])
        try await kubectl(["delete", "pod/" + second.pod, "--force", "--grace-period=0", "--wait=false", "--ignore-not-found"])
        try await kubectl(["wait", "--for=delete", "job/" + firstRun.name, "--timeout=20s"], timeout: 25)
        try await until("real Job removal", seconds: 35) { archive.run(firstRun.id)?.ended != nil }

        let offline = BatchLogArchive(directory: directory)
        let suite = "BatchLogArchiveKind." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw DesktopReadError("Could not isolate test preferences") }
        let workspace = DesktopWorkspace(maintenance: MaintenanceSessions(), betaPreferences: .init(defaults: defaults))
        defer {
            workspace.close()
            defaults.removePersistentDomain(forName: suite)
        }
        workspace.synchronize(with: model)
        workspace.setKind(.cronjobs)
        guard workspace.setNamespace(scope) || workspace.namespace == scope else {
            throw DesktopReadError("Could not scope the batch workspace to the fixture namespace")
        }
        workspace.openBatchArchive()
        workspace.selectBatchArchive(firstRun.id)
        guard workspace.isShowingBatchArchive, workspace.batchArchiveSelection == firstRun.id,
              let workspaceScope = workspace.batchArchiveScope,
              let saved = offline.runs(scope: workspaceScope, namespace: workspace.namespace).first,
              saved.id == firstRun.id, saved.streams.count == 2,
              saved.streams.contains(where: { $0.podUID == second.podUID && $0.state == .interrupted }) else {
            throw DesktopReadError("The batch workspace did not reopen the removed Job archive")
        }
        let firstText = try offline.text(run: saved.id, stream: first.id)
        let secondText = try offline.text(run: saved.id, stream: second.id)
        guard firstText.contains("archive-proof:" + first.pod), secondText.contains("archive-proof:" + second.pod) else {
            throw DesktopReadError("Saved Kubernetes logs do not match both Pod identities")
        }
        print("PASS kind batch archive: actual Job retry, worker stop, Job reap and both Pod logs reopened from the batch workspace")
    }

    @discardableResult
    private static func call(_ command: Command, input: String? = nil, timeout: TimeInterval = 20) async throws -> String {
        let result = try await CommandRunner.runInMemory(command, input: input.map { Data($0.utf8) }, timeout: timeout)
        guard result.succeeded else { throw DesktopReadError(result.errorText) }
        return String(decoding: result.stdout, as: UTF8.self).trimmed
    }

    private static func until(_ description: String, seconds: Int = 12, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DesktopReadError("Timed out verifying " + description) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
