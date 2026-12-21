#if os(macOS)
import Darwin
import Foundation
import JavaScriptCore

/// Runs one `shepherd_workflow` script in a disposable process (`Shepherd --kestrel-rpc --internal-workflow-worker`), in
/// JavaScriptCore with the pi runtime's script API (`runs.run`, `runs.all`, `runs.steer`, `runs.status`, `runs.cancel`)
/// and its limits: 512 calls, 64 in flight, 64 KiB per request and result, two seconds for one synchronous stretch.
/// The script reaches nothing but strings it sends the host; this is restricted execution, not an OS sandbox.
///
/// The host writes the start (`{"script","stateEnabled"}`) and then each call's answer (`{"id","value"|"error"}`), one a
/// line; the worker writes `{"type":"call","text"}` for each call and `{"type":"done","text"}` once, then exits.
public enum WorkflowWorker {
    public static let argument = "--internal-workflow-worker"
    static let syncLimit: TimeInterval = 2

    private static let output = NSLock()
    nonisolated(unsafe) private static var busySince: Date?
    private static let busy = NSLock()

    private static func write(_ type: String, _ text: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["type": type, "text": text]) else { return }
        output.withLock { FileHandle.standardOutput.write(data + Data([10])) }
    }

    private static func fail(_ message: String) -> Never {
        let text = (try? JSONSerialization.data(withJSONObject: ["error": "Workflow script failed: \(String(message.prefix(2000)))"]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        write("done", text)
        exit(0)
    }

    public static func run() -> Never {
        guard let line = readLine(), let start = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let script = start["script"] as? String else { fail("no script") }
        let stateEnabled = start["stateEnabled"] as? Bool == true
        // One synchronous stretch past the limit, or a heap past 256 MB, ends the workflow.
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 0.1)
                if let since = busy.withLock({ busySince }), Date().timeIntervalSince(since) > syncLimit {
                    fail("Script execution timed out after \(Int(syncLimit * 1000))ms")
                }
                var info = mach_task_basic_info()
                var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
                let status = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
                }
                if status == KERN_SUCCESS, info.resident_size > 256 * 1024 * 1024 { fail("Workflow worker ran out of memory") }
            }
        }
        guard let context = JSContext() else { fail("no JavaScript context") }
        var exception: String?
        context.exceptionHandler = { _, value in exception = value?.toString() }
        func evaluate(_ code: String) -> JSValue? {
            busy.withLock { busySince = Date() }
            defer { busy.withLock { busySince = nil } }
            exception = nil
            let value = context.evaluateScript(code)
            if let exception { fail(exception) }
            return value
        }
        _ = evaluate(bootstrap(stateEnabled: stateEnabled))
        context.setObject(script, forKeyedSubscript: "__script" as NSString)
        _ = evaluate(#"""
            (async () => { "use strict"; return await (new (Object.getPrototypeOf(async function () {}).constructor)("runs", "state", __script))(runs, state); })()
              .then(value => {
                if (pending.size) throw new Error("Workflow returned with pending calls; await or return every runs/state call");
                const text = encode(value === undefined ? null : value);
                if (text.length > 65536) throw new Error("Workflow result exceeds 64 KiB");
                outcome = { value: JSON.parse(text) };
              }).catch(error => { outcome = { error: String((error && error.message) || error).slice(0, 16384) }; });
            delete globalThis.__script; void 0;
            """#)
        while true {
            guard let drained = evaluate("drain()")?.toString(), drained.utf8.count <= 1024 * 1024,
                  let frame = (try? JSONSerialization.jsonObject(with: Data(drained.utf8))) as? [String: Any] else { fail("Invalid workflow output") }
            for message in frame["messages"] as? [String] ?? [] { write("call", message) }
            if let outcome = frame["outcome"] as? [String: Any] {
                let text = (try? JSONSerialization.data(withJSONObject: outcome)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                write("done", text)
                exit(0)
            }
            guard let reply = readLine() else { exit(0) }
            context.setObject(reply, forKeyedSubscript: "incoming" as NSString)
            _ = evaluate("receive(); delete globalThis.incoming; void 0")
        }
    }

    /// The script's API, as the pi runtime's worker defines it.
    static func bootstrap(stateEnabled: Bool) -> String {
        #"""
        "use strict";
        const pending = new Map();
        const outbox = [];
        let sequence = 0, outcome;
        const encode = JSON.stringify.bind(JSON);
        function request(method, args) {
          if (sequence >= 512) return Promise.reject(new Error("Workflow call limit exceeded"));
          if (pending.size >= 64) return Promise.reject(new Error("Workflow request queue is full"));
          const id = ++sequence;
          const text = encode({ id, method, args });
          if (text.length > 65536) return Promise.reject(new Error("Workflow request exceeds 64 KiB"));
          outbox.push(text);
          return new Promise((resolve, reject) => pending.set(id, { resolve, reject }));
        }
        const runs = Object.freeze({
          run: (key, params) => request("run", { key, params }),
          all: (items) => request("all", { items }),
          steer: (key, message, options = {}) => request("steer", { key, message, options }),
          status: (key) => request("status", { key }),
          cancel: (key) => request("cancel", { key })
        });
        """# + "\nconst state = " + (stateEnabled ? #"Object.freeze({ get: (key) => request("state.get", { key }), set: (key, value) => request("state.set", { key, value }) })"# : "undefined") + ";\n" + #"""
        function receive() {
          const message = JSON.parse(incoming);
          const entry = pending.get(message.id);
          if (!entry) return;
          pending.delete(message.id);
          message.error === undefined ? entry.resolve(message.value) : entry.reject(new Error(message.error));
        }
        function drain() {
          const messages = outbox.splice(0);
          return encode({ messages, outcome });
        }
        """#
    }
}
#endif
