import Foundation

// MARK: - Demo mode (`--demo`)
//
// Fabricated jobs, projects and telemetry, so the app can be screenshotted
// for the README (or shown off at a demo) without touching real jobs or the
// network. Demo mode redirects the poll loop to this fixture set and
// replaces the `jobs.follow` telemetry stream with a deterministic local
// generator, so the app looks and behaves exactly as it does against a real
// backend — including the widget snapshot, menu-bar label and "time left"
// chips.
//
// Extra knobs (demo mode only):
//   --demo-filter=me|all|<name>   user filter after the first poll
//   --demo-select=<job id>        featured job after the first poll
//   --demo-tab=<name>             chart tab shown in the detail pane
//
// Nothing here writes to UserDefaults or disk, so the user's real scope,
// filter and settings are untouched.

enum DemoData {
    static let isActive = ProcessInfo.processInfo.arguments.contains("--demo")

    /// The demo user — fixture jobs owned by this name count as "mine".
    static let username = "alice"

    static let forcedFilter: String? = DemoData.value(of: "--demo-filter")
    static let forcedSelection: String? = DemoData.value(of: "--demo-select")
    static let forcedTab: String? = DemoData.value(of: "--demo-tab")

    private static func value(of flag: String) -> String? {
        for argument in ProcessInfo.processInfo.arguments where argument.hasPrefix(flag + "=") {
            return String(argument.dropFirst(flag.count + 1))
        }
        return nil
    }

    // MARK: Projects

    struct ProjectFixture {
        let id: String
        let title: String
    }

    static let projects = [
        ProjectFixture(id: "demo-neurolab", title: "NeuroLab HPC"),
        ProjectFixture(id: "demo-genome", title: "Genome Atlas"),
        ProjectFixture(id: "demo-climate", title: "Climate Sandbox"),
    ]

    /// Row label for the project scope — the personal workspace is not a
    /// project, matching the real all-projects sweep which tags personal
    /// jobs with "Personal".
    static func projectTitle(_ id: String?) -> String? {
        guard let id else { return "Personal" }
        return projects.first(where: { $0.id == id })?.title
    }

    // MARK: Jobs

    struct JobFixture {
        var id: String
        var name: String
        var app: String
        var appVersion: String
        var category: String
        var projectId: String?        // nil = personal workspace
        var owner: String
        var state: String             // RUNNING / IN_QUEUE
        var startedMinutesAgo: Double
        var hoursLeft: Double?        // nil = no expiry; negative = expired
        var cpuUsed: Double           // cores
        var cpuCapacity: Double
        var memUsedGiB: Double
        var memCapacityGiB: Double
        var gpus: Int?                // nil = CPU-only job
        var gpuUsed: Double           // GPUs busy, 0…gpus
        var vramUsedGiB: Double
        var sshPort: Int?
    }

    static let jobs: [JobFixture] = [
        // The featured job — a busy 4×A100 run owned by the demo user.
        JobFixture(
            id: "demo-1", name: "Protein folding screen, batch 42",
            app: "PyTorch", appVersion: "2.4.1", category: "gpu-a100",
            projectId: "demo-neurolab", owner: "alice", state: "RUNNING",
            startedMinutesAgo: 192, hoursLeft: 14.2,
            cpuUsed: 41.5, cpuCapacity: 64, memUsedGiB: 118, memCapacityGiB: 256,
            gpus: 4, gpuUsed: 2.6, vramUsedGiB: 214, sshPort: 2213),
        JobFixture(
            id: "demo-2", name: "AlphaFold3 predictions, CASP16 set",
            app: "AlphaFold", appVersion: "3.0.2", category: "gpu-a100",
            projectId: "demo-neurolab", owner: "alice", state: "RUNNING",
            startedMinutesAgo: 546, hoursLeft: 38,
            cpuUsed: 22, cpuCapacity: 64, memUsedGiB: 96, memCapacityGiB: 256,
            gpus: 2, gpuUsed: 1.8, vramUsedGiB: 132, sshPort: 2207),
        JobFixture(
            id: "demo-3", name: "Genome assembly, GRCh38 samples",
            app: "BWA-MEM2", appVersion: "2.2.1", category: "cpu-standard",
            projectId: "demo-genome", owner: "mikkel", state: "RUNNING",
            startedMinutesAgo: 48, hoursLeft: 6.4,
            cpuUsed: 61.2, cpuCapacity: 64, memUsedGiB: 202, memCapacityGiB: 256,
            gpus: nil, gpuUsed: 0, vramUsedGiB: 0, sshPort: nil),
        JobFixture(
            id: "demo-4", name: "Molecular dynamics, water box 1M",
            app: "GROMACS", appVersion: "2024.3", category: "gpu-a100",
            projectId: "demo-genome", owner: "sofia", state: "RUNNING",
            startedMinutesAgo: 684, hoursLeft: 0.6,
            cpuUsed: 12.4, cpuCapacity: 64, memUsedGiB: 64, memCapacityGiB: 256,
            gpus: 1, gpuUsed: 0.92, vramUsedGiB: 71, sshPort: nil),
        JobFixture(
            id: "demo-5", name: "LLM eval harness, v2 sweep",
            app: "vLLM", appVersion: "0.6.4", category: "gpu-a100",
            projectId: "demo-neurolab", owner: "jonas", state: "RUNNING",
            startedMinutesAgo: 1560, hoursLeft: 74,
            cpuUsed: 9.8, cpuCapacity: 64, memUsedGiB: 52, memCapacityGiB: 256,
            gpus: 1, gpuUsed: 0.97, vramUsedGiB: 76, sshPort: nil),
        JobFixture(
            id: "demo-6", name: "fMRI preprocessing, batch 12",
            app: "FSL", appVersion: "6.0.7", category: "cpu-standard",
            projectId: "demo-neurolab", owner: "alice", state: "IN_QUEUE",
            startedMinutesAgo: 0, hoursLeft: nil,
            cpuUsed: 0, cpuCapacity: 32, memUsedGiB: 0, memCapacityGiB: 128,
            gpus: nil, gpuUsed: 0, vramUsedGiB: 0, sshPort: nil),
        JobFixture(
            id: "demo-7", name: "Bayesian optimization sweep",
            app: "R", appVersion: "4.4.1", category: "cpu-fat",
            projectId: nil, owner: "mikkel", state: "RUNNING",
            startedMinutesAgo: 330, hoursLeft: 19.5,
            cpuUsed: 4.2, cpuCapacity: 16, memUsedGiB: 22, memCapacityGiB: 64,
            gpus: nil, gpuUsed: 0, vramUsedGiB: 0, sshPort: nil),
        JobFixture(
            id: "demo-8", name: "Rainfall downscaling, DK 2km grid",
            app: "ClimateTools", appVersion: "1.8.0", category: "cpu-standard",
            projectId: "demo-climate", owner: "sofia", state: "IN_QUEUE",
            startedMinutesAgo: 0, hoursLeft: nil,
            cpuUsed: 0, cpuCapacity: 32, memUsedGiB: 0, memCapacityGiB: 128,
            gpus: nil, gpuUsed: 0, vramUsedGiB: 0, sshPort: nil),
        // Allocation ran out while the provider still lists the job —
        // exercises the red "expired" path.
        JobFixture(
            id: "demo-9", name: "Render farm, Arnold frames",
            app: "Blender", appVersion: "4.1.1", category: "gpu-l40s",
            projectId: "demo-climate", owner: "jonas", state: "RUNNING",
            startedMinutesAgo: 1800, hoursLeft: -1.8,
            cpuUsed: 0, cpuCapacity: 16, memUsedGiB: 0, memCapacityGiB: 64,
            gpus: 1, gpuUsed: 0, vramUsedGiB: 0, sshPort: nil),
    ]

    static func fixture(for jobId: String) -> JobFixture? {
        jobs.first(where: { $0.id == jobId })
    }

    // MARK: Status page fixture
    //
    // All green plus one upcoming maintenance window — the honest-looking
    // state the README screenshots show.

    static func statusSnapshot(now: Double) -> StatusSnapshot {
        StatusSnapshot(
            banner: "All systems are operational",
            bannerLevel: "green",
            services: [
                StatusService(name: "UCloud: DeiC Interactive HPC", level: "green", state: "Operational"),
                StatusService(name: "— Provider: Bitten", level: "green", state: "Operational"),
                StatusService(name: "— Provider: Odense", level: "green", state: "Operational"),
                StatusService(name: "Hippo: Local Slurm Cluster", level: "green", state: "Operational"),
            ],
            ongoing: [],
            upcoming: [
                StatusEvent(
                    title: "Scheduled maintenance of the Bitten interconnect",
                    severity: 5,
                    period: "Dec 3, 09:00",
                    summary: "Core networking equipment is being updated; brief outages of a few minutes are possible."),
            ],
            fetchedAt: now)
    }

    // MARK: Model construction

    private static let gib = 1_073_741_824.0

    /// UCloud principals are plain usernames here; the UI splits off any
    /// "#number" suffix itself.
    static func job(_ f: JobFixture, now: Double) -> Job {
        var updates: [JobUpdate] = []
        if let port = f.sshPort {
            updates.append(JobUpdate(status:
                "SSH: Connected! Available at: ssh alice@ssh.demo.ucloud.example -p \(port)"))
        }
        return Job(
            id: f.id,
            owner: JobOwner(createdBy: f.owner, project: f.projectId),
            specification: JobSpec(
                name: f.name,
                application: AppRef(name: f.app, version: f.appVersion),
                product: ProductRef(id: nil, category: f.category, provider: nil)),
            status: JobStatus(
                state: f.state,
                startedAt: f.state == "IN_QUEUE" ? nil : now - f.startedMinutesAgo * 60_000,
                expiresAt: f.hoursLeft.map { now + $0 * 3_600_000 },
                resolvedApplication: nil,
                resolvedSupport: ResolvedSupport(support: SupportBuckets(
                    docker: SupportFlags(utilization: true),
                    native: nil,
                    virtualMachine: nil))),
            updates: updates)
    }

    static func utilization(_ f: JobFixture) -> Utilization {
        Utilization(
            capacity: CpuAndMemory(
                cpu: f.cpuCapacity,
                memory: f.memCapacityGiB * gib,
                gpu: f.gpus.map(Double.init),
                gpuMemory: f.gpus.map { Double($0) * 80 * gib }),
            usedCapacity: CpuAndMemory(
                cpu: f.cpuUsed,
                memory: f.memUsedGiB * gib,
                gpu: f.gpus.map { _ in f.gpuUsed },
                gpuMemory: f.gpus.map { _ in f.vramUsedGiB * gib }),
            queueStatus: QueueStatus(running: nil, pending: nil))
    }

    // MARK: Telemetry
    //
    // A slow sine per series plus smoothed jitter, seeded by the job id.
    // Sample slots are derived from absolute time, so every poll extends
    // the same series instead of redrawing it from scratch.

    /// yUnit wire values, same as the real stream: 3 = percent, 4 = bytes,
    /// 5 = bytes/s.
    private static let percentUnit = 3
    private static let bytesUnit = 4
    private static let bytesPerSecondUnit = 5

    static func charts(for jobId: String, now: Double) -> [VizChart] {
        guard let f = fixture(for: jobId), f.state == "RUNNING", (f.hoursLeft ?? 1) > 0 else {
            return []
        }

        var charts: [VizChart] = []
        charts.append(chart(
            jobId, tab: "CPU", seriesName: "CPU usage",
            base: f.cpuUsed * 100, amplitude: f.cpuCapacity * 6, noise: 320, period: 260,
            unit: percentUnit, maximum: f.cpuCapacity * 100, now: now))
        if let gpus = f.gpus {
            charts.append(chart(
                jobId, tab: "GPU", seriesName: "GPU usage",
                base: f.gpuUsed * 100, amplitude: 24, noise: 14, period: 170,
                unit: percentUnit, maximum: Double(gpus) * 100, now: now))
            charts.append(chart(
                jobId, tab: "GPU memory", seriesName: "VRAM used",
                base: f.vramUsedGiB * gib, amplitude: 6 * gib, noise: 1.4 * gib, period: 640,
                unit: bytesUnit, maximum: Double(gpus) * 80 * gib, now: now))
        }
        charts.append(chart(
            jobId, tab: "Memory", seriesName: "Memory used",
            base: f.memUsedGiB * gib, amplitude: 4 * gib, noise: 0.9 * gib, period: 860,
            unit: bytesUnit, maximum: f.memCapacityGiB * gib, now: now))
        charts.append(VizChart(
            id: jobId + "/Network", channel: "demo", yAxisColumn: 0,
            tab: "Network", icon: 0,
            series: [
                VizSeriesSpec(name: "eth0 receive", column: 0),
                VizSeriesSpec(name: "eth0 transmit", column: 1),
            ],
            yUnit: bytesPerSecondUnit, yMinimum: 0, yMaximum: nil,
            data: [
                series(jobId + "/in", base: 42e6, amplitude: 14e6, noise: 5e6, period: 130, count: 120, now: now),
                series(jobId + "/out", base: 7e6, amplitude: 3e6, noise: 1.2e6, period: 210, count: 120, now: now),
            ]))
        return charts
    }

    /// The popover/widget CPU sparkline history, in percent of capacity.
    static func cpuHistory(for jobId: String, now: Double) -> [Double] {
        guard let f = fixture(for: jobId), f.state == "RUNNING", (f.hoursLeft ?? 1) > 0,
              f.cpuCapacity > 0 else { return [] }
        let points = series(
            jobId + "/CPU", base: f.cpuUsed * 100, amplitude: f.cpuCapacity * 6,
            noise: 320, period: 260, count: 90, now: now)
        return points.map { min(100, max(0, $0.v / (f.cpuCapacity * 100) * 100)) }
    }

    private static func chart(
        _ jobId: String, tab: String, seriesName: String,
        base: Double, amplitude: Double, noise: Double, period: Double,
        unit: Int, maximum: Double, now: Double) -> VizChart {
        VizChart(
            id: jobId + "/" + tab, channel: "demo", yAxisColumn: 0,
            tab: tab, icon: 0,
            series: [VizSeriesSpec(name: seriesName, column: 0)],
            yUnit: unit, yMinimum: 0, yMaximum: maximum,
            data: [series(jobId + "/" + tab, base: base, amplitude: amplitude,
                          noise: noise, period: period, count: 120, now: now)])
    }

    /// One series of `count` samples at the 5 s poll cadence, ending now.
    private static func series(
        _ seedText: String, base: Double, amplitude: Double, noise: Double,
        period: Double, count: Int, now: Double) -> [VizPoint] {
        let seed = fnv(seedText)
        let step = 5_000.0
        var points: [VizPoint] = []
        points.reserveCapacity(count)
        for index in 0..<count {
            let t = now - Double(count - 1 - index) * step
            let slot = Int(t / step)
            let phase = 2 * Double.pi * (t / 1000) / period
            let wobble = (jitter(seed, slot - 1) + jitter(seed, slot) + jitter(seed, slot + 1)) / 3
            var v = base + amplitude * sin(phase) + noise * wobble
            v = max(0, v)
            points.append(VizPoint(t: t, v: v))
        }
        return points
    }

    private static func fnv(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    /// SplitMix64-style hash folded to [-1, 1] — deterministic per
    /// (seed, slot), so series stay continuous across polls.
    private static func jitter(_ seed: UInt64, _ slot: Int) -> Double {
        var z = seed &+ UInt64(truncatingIfNeeded: slot) &* 0x9E3779B97F4A7C15
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z ^= z >> 31
        return Double(z & 0xFFFF) / 65_535.0 * 2 - 1
    }
}
