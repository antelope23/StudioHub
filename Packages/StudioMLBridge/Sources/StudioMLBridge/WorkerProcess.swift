import Darwin
import Dispatch
import Foundation

struct WorkerCommand: Sendable {
    let executable: URL
    let arguments: [String]
    let directory: URL
    var environment: [String: String]? = nil

    static func studioWorker(directory: URL, ssdRoot: URL, environment: [String: String]) -> Self {
        var environment = environment
        environment["STUDIOHUB_SSD_ROOT"] = ssdRoot.path(percentEncoded: false)
        let storageScript = directory.deletingLastPathComponent().appendingPathComponent("Scripts/ssd_env.sh")
        return Self(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [
                "-p", "-c", shellLauncher, "studiohub-worker",
                storageScript.path(percentEncoded: false), pythonLauncher
            ],
            directory: directory,
            environment: environment
        )
    }

    private static let shellLauncher = #"""
        set -euo pipefail
        source "$1"
        ssd_prepare
        python="$STUDIOHUB_SSD_ROOT/.venv/bin/python"
        [[ -x "$python" ]] || ssd_error 'Run Scripts/setup_ssd_env.sh first.'
        exec "$python" -B -c "$2"
        """#

    // The CLI worker starts each inference child in a separate session. Here
    // the Swift supervisor owns termination, so every child inherits its group.
    private static let pythonLauncher = """
        import os
        import subprocess
        import sys
        from studio_worker import worker

        def run_child(command, directory, payload=None):
            with subprocess.Popen(
                command, cwd=directory, env={**os.environ, "PYTHONPATH": str(worker.WORKER_ROOT)},
                stdin=subprocess.PIPE if payload is not None else subprocess.DEVNULL,
                stdout=sys.stderr, stderr=sys.stderr, text=True,
            ) as child:
                child.communicate(payload)
                if child.returncode:
                    raise subprocess.CalledProcessError(child.returncode, command)

        worker.run_child = run_child
        sys.exit(worker.main())
        """
}

// The bridge's queue owns all mutable state, including signal delivery.
final class WorkerProcess: @unchecked Sendable {
    private let queue: DispatchQueue
    private let process = Process()
    private let onStdout: (Data?) -> Void
    private let onPipeError: (StudioMLBridgeError) -> Void
    private var onExit: ((Int32, String) -> Void)?
    private var input: DispatchIO?
    private var stdout: DispatchIO?
    private var stderr: DispatchIO?
    private var stderrTail = Data()
    private var group: pid_t?
    private var status: Int32?
    private var stopping = false
    private var paused = false

    init(
        command: WorkerCommand, queue: DispatchQueue,
        onStdout: @escaping (Data?) -> Void,
        onPipeError: @escaping (StudioMLBridgeError) -> Void,
        onExit: @escaping (Int32, String) -> Void
    ) {
        self.queue = queue
        self.onStdout = onStdout
        self.onPipeError = onPipeError
        self.onExit = onExit
        process.executableURL = command.executable
        process.arguments = command.arguments
        process.currentDirectoryURL = command.directory
        process.environment = command.environment
    }

    func start(request: Data) throws {
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let writer = stdinPipe.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw StudioMLBridgeError.pipeFailed(operation: "stdin setup", code: errno)
        }
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.terminationHandler = { [weak self] process in
            let status = process.terminationReason == .uncaughtSignal
                ? -process.terminationStatus : process.terminationStatus
            self?.queue.async { [weak self] in self?.didExit(status) }
        }
        try process.run()

        // Foundation launches into a new group on macOS. Verify before using a
        // negative PID, including when only the leader's children remain.
        let pid = process.processIdentifier
        guard pid > 1 else { throw StudioMLBridgeError.processGroupUnavailable }
        let pgid = getpgid(pid)
        let leaderExited = pgid == -1 && errno == ESRCH
        if pid != getpgrp(), pgid == pid || (leaderExited && !Self.groupMembers(pid).isEmpty) {
            group = pid
        } else if !leaderExited {
            kill(pid, SIGKILL)
            process.waitUntilExit()
            throw StudioMLBridgeError.processGroupUnavailable
        }

        stdout = read(stdoutPipe.fileHandleForReading, isStdout: true)
        stderr = read(stderrPipe.fileHandleForReading, isStdout: false)

        let channel = Self.channel(writer)
        input = channel
        channel.write(offset: 0, data: request.withUnsafeBytes { DispatchData(bytes: $0) }, queue: queue) {
            [weak self] done, _, error in
            guard done, let self else { return }
            self.closeInput()
            // Early worker exits can report the real error on stdout or stderr.
            if error != 0, error != EPIPE, !self.stopping {
                self.onPipeError(.pipeFailed(operation: "stdin write", code: error))
            }
        }
    }

    func setPaused(_ value: Bool) -> Bool {
        guard !stopping, status == nil, paused != value else { return false }
        guard signal(value ? SIGSTOP : SIGCONT) else { return false }
        paused = value
        if value { verifyGroupPaused() }
        return true
    }

    func terminate() {
        guard !stopping else { return }
        stopping = true
        signal(SIGTERM)
        if paused {
            // Let a stopped worker handle the pending SIGTERM and clean up.
            signal(SIGCONT)
            paused = false
        }
        closeInput()
        if group != nil {
            queue.asyncAfter(deadline: .now() + .seconds(3)) { [weak self] in
                self?.killRemainingProcesses()
            }
        }
        finishIfReady()
    }

    private func read(_ handle: FileHandle, isStdout: Bool) -> DispatchIO {
        let channel = Self.channel(handle)
        channel.setLimit(lowWater: 1)
        channel.setLimit(highWater: 64 * 1024)
        channel.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, bytes, error in
            guard let self else { return }
            if let bytes, !bytes.isEmpty {
                if isStdout {
                    self.onStdout(Data(bytes))
                } else {
                    self.stderrTail.append(Data(bytes))
                    let excess = self.stderrTail.count - 16 * 1024
                    if excess > 0 { self.stderrTail.removeFirst(excess) }
                }
            }
            if error != 0, !self.stopping {
                self.onPipeError(.pipeFailed(operation: isStdout ? "stdout read" : "stderr read", code: error))
            }
            guard done else { return }
            if isStdout {
                self.onStdout(nil)
                self.stdout?.close()
                self.stdout = nil
            } else {
                self.stderr?.close()
                self.stderr = nil
            }
            self.finishIfReady()
        }
        return channel
    }

    private static func channel(_ file: FileHandle) -> DispatchIO {
        DispatchIO(type: .stream, fileDescriptor: file.fileDescriptor, queue: .global()) { _ in
            try? file.close()
        }
    }

    private func closeInput() {
        input?.close(flags: .stop)
        input = nil
    }

    @discardableResult
    private func signal(_ number: Int32) -> Bool {
        guard let group else { return false }
        return kill(-group, number) == 0
    }

    private func verifyGroupPaused() {
        guard paused, !stopping, let group else { return }
        let members = Self.groupMembers(group)
        let stopped = members.allSatisfy { pid in
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) != size { return false }
            return info.pbi_status == UInt32(SSTOP) || info.pbi_status == UInt32(SZOMB)
        }
        // Group signals use a membership snapshot. Recheck for a child forked
        // while the signal was reaching its parent.
        guard !members.isEmpty, !stopped || members != Self.groupMembers(group) else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
            guard let self, self.paused, !self.stopping else { return }
            self.signal(SIGSTOP)
            self.verifyGroupPaused()
        }
    }

    private static func groupMembers(_ group: pid_t) -> Set<pid_t> {
        let capacity = max(16, Int(proc_listpgrppids(group, nil, 0)))
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes {
            Int(proc_listpgrppids(group, $0.baseAddress, Int32($0.count)))
        }
        return Set(pids.prefix(max(0, count)))
    }

    private func killRemainingProcesses() {
        guard onExit != nil else { return }
        guard groupStillRunning() else {
            finishIfReady()
            return
        }
        signal(SIGKILL)
        queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
            self?.killRemainingProcesses()
        }
    }

    private func groupStillRunning() -> Bool {
        guard let group else { return false }
        if !Self.groupMembers(group).isEmpty { return true }
        self.group = nil
        return false
    }

    private func didExit(_ status: Int32) {
        self.status = status
        // A crashed leader may have left inference children holding pipe FDs.
        if groupStillRunning() { terminate() }
        finishIfReady()
    }

    private func finishIfReady() {
        guard let status, stdout == nil, stderr == nil, let onExit else { return }
        guard !groupStillRunning() else { return }
        self.onExit = nil
        closeInput()
        onExit(status, String(decoding: stderrTail, as: UTF8.self))
    }
}
