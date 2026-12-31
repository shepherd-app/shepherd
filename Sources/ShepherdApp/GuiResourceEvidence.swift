import Darwin
import Foundation

/// Local-only GUI process evidence for the next sudden exit. Numeric-only, bounded, never
/// uploaded: the file lives in the active diagnostics cache directory so opt-out deletes it
/// with the rest of the cache and each consent gets its own directory. Sampling reuses the
/// 60-second diagnostics cadence; writes run off main and off the server queues.
enum GuiResourceEvidence {
    static let fileName = "gui-resources.json"
    static let maxSamples = 10
    static let maxBytes = 16 * 1024

    /// Fixed allowlist. `gui.*` keys are not in `ShepherdDiagnostics.resourceKeys`, so even
    /// an accidental pass to `recordResources` filters them out before any upload.
    nonisolated static let keys: Set<String> = [
        "gui.uptime_seconds",
        "gui.footprint_bytes",
        "gui.vm_region_count",
        "gui.malloc_inuse_bytes",
        "gui.malloc_allocated_bytes",
        "gui.malloc_blocks",
        "gui.transcript_threads",
        "gui.transcript_rows",
        "gui.transcript_messages",
        "gui.transcript_retained_bytes",
        "gui.transcript_cached_parses"
    ]

    /// Numeric-only, finite, non-negative values for the allowlisted keys.
    nonisolated static func sanitized(_ values: [String: Double]) -> [String: Double] {
        values.filter { keys.contains($0.key) && $0.value.isFinite && $0.value >= 0 }
    }

    /// One GUI process sample: footprint and VM region count from `task_info`, malloc
    /// in-use versus allocated bytes and blocks from `malloc_zone_statistics`, plus the
    /// caller's aggregate transcript counts. No heap walk, no paths, no identifiers.
    /// Safe to call off main; omitted keys mean the syscall failed this sample.
    nonisolated static func sample(transcript: [String: Double] = [:]) -> [String: Double] {
        var values = sanitized(transcript)
        values["gui.uptime_seconds"] = ProcessInfo.processInfo.systemUptime
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            values["gui.footprint_bytes"] = Double(info.phys_footprint)
            values["gui.vm_region_count"] = Double(info.region_count)
        }
        var stats = malloc_statistics_t()
        malloc_zone_statistics(malloc_default_zone(), &stats)
        values["gui.malloc_inuse_bytes"] = Double(stats.size_in_use)
        values["gui.malloc_allocated_bytes"] = Double(stats.size_allocated)
        values["gui.malloc_blocks"] = Double(stats.blocks_in_use)
        return sanitized(values)
    }

    /// Bounded local persistence. Samples the process and appends one record, keeping
    /// the last `maxSamples`, and writes atomically so a sudden exit leaves the previous
    /// file or the new one, never a partial write. Every method runs on the actor's
    /// executor, off main and off the server queues; never touches Sentry.
    actor Recorder {
        private let directory: URL
        private let fileName: String
        private let maxSamples: Int
        private let maxBytes: Int

        init(directory: URL, fileName: String = GuiResourceEvidence.fileName,
             maxSamples: Int = GuiResourceEvidence.maxSamples, maxBytes: Int = GuiResourceEvidence.maxBytes) {
            self.directory = directory
            self.fileName = fileName
            self.maxSamples = maxSamples
            self.maxBytes = maxBytes
        }

        var fileURL: URL { directory.appendingPathComponent(fileName) }

        /// Samples the process on this executor and appends the record. The caller
        /// supplies aggregate transcript counts (cheap, taken on main); the syscalls
        /// and file I/O here never run on main.
        func record(transcript: [String: Double] = [:]) {
            store(GuiResourceEvidence.sample(transcript: transcript))
        }

        /// Appends one sanitized sample. Drops the write when the directory is gone
        /// (opt-out removed the cache) rather than recreating storage.
        func append(_ sample: [String: Double]) {
            store(GuiResourceEvidence.sanitized(sample))
        }

        private func store(_ sample: [String: Double]) {
            guard !sample.isEmpty else { return }
            var samples = read()
            samples.append(sample)
            samples = Array(samples.suffix(max(1, maxSamples)))
            guard let data = try? JSONSerialization.data(withJSONObject: samples, options: [.sortedKeys]),
                  data.count <= maxBytes else { return }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return }
            try? data.write(to: fileURL, options: .atomic)
        }

        /// The samples on disk, sanitized and bounded. The file size is checked before
        /// loading so a swollen file never allocates past the bound (the post-load check
        /// below stays as a backstop for a file that grows mid-read). Empty when the
        /// file is missing or unreadable; never throws.
        func read() -> [[String: Double]] {
            if let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.intValue,
               size > maxBytes { return [] }
            guard let data = try? Data(contentsOf: fileURL),
                  data.count <= maxBytes,
                  let json = try? JSONSerialization.jsonObject(with: data),
                  let array = json as? [[String: Any]] else { return [] }
            return Array(array.suffix(max(1, maxSamples))).map { row in
                var values: [String: Double] = [:]
                for (key, value) in row {
                    if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                        values[key] = number.doubleValue
                    }
                }
                return GuiResourceEvidence.sanitized(values)
            }.filter { !$0.isEmpty }
        }
    }
}
