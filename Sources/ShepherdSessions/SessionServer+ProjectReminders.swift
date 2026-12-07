import Foundation
import ShepherdCore
import ShepherdProtocol

/// The coordinator's reminders (`project_set_reminder`). Each is durable in its Project; the only timer is one owner-queue deadline
/// for the earliest due one, kept in memory and re-armed from the saved due times on every commit and at startup, the way an
/// execution lease's deadline is re-armed from its saved admission time. A due reminder leaves the Project and becomes a queued
/// wake-up message in the same commit, so it fires once; the coordinator is woken like a worker event (`pumpProject`).
///
/// A paused Project's reminders wait and come due on resume: the reason for one (work that may have stalled, a decision still
/// owed) outlives a pause, and dropping it would bring back the silence it was set against. While the host drains for an update
/// nothing fires either: the coordinator turn it would start can't park, so it would hold the drain open, and the reminder is
/// still saved for the next build to fire.
extension SessionServer {
    static func projectRemindersCanFire(_ p: Project) -> Bool {
        !p.paused && !p.archived && p.messages.count < 64
    }

    /// Server queue.
    func armProjectReminders() {
        guard projectsEnabled, !drainingForUpdate,
              let due = store.state.projects.filter(Self.projectRemindersCanFire).flatMap(\.reminders).map(\.dueAt).min() else {
            projectReminderAlarm = nil; return
        }
        if let armed = projectReminderAlarm, armed.dueAt <= due { return }
        let alarm = UUID()
        projectReminderAlarm = (due, alarm)
        // Wall-clock, so a Mac that slept past the due time fires on waking rather than that much later.
        queue.asyncAfter(wallDeadline: .now() + max(0, (due - Date().timeIntervalSince1970 * 1000) / 1000)) { [weak self] in
            guard let self, self.projectReminderAlarm?.id == alarm else { return }
            self.projectReminderAlarm = nil
            // Its commit re-arms for the next one; nothing to commit leaves it for the next commit.
            self.fireDueProjectReminders()
        }
    }

    /// Server queue.
    func fireDueProjectReminders() {
        guard projectsEnabled, !drainingForUpdate, onProjectRuntimeLaunch != nil else { return }
        let now = Date().timeIntervalSince1970 * 1000
        for project in store.state.projects where Self.projectRemindersCanFire(project) && project.reminders.contains(where: { $0.dueAt <= now }) {
            changeRuntimeProject(project.id, { p in
                guard Self.projectRemindersCanFire(p) else { return }
                Self.fireProjectReminders(&p, now: now)
            }) { p in
                guard self.projectsEnabled, !p.paused, p.messages.contains(where: { $0.reminder != nil && $0.phase == .queued }) else { return }
                // A running Project after a restart has no run until something wakes it (`wakeProjectsInterruptedByRestart`); a
                // reminder the coordinator set during an earlier run is that wake, once.
                if self.projectRunStarts[p.id] == nil { self.projectRunStarts[p.id] = Date() }
                self.pumpProject(p.id)
            }
        }
    }

    /// Moves every due reminder out of `p`: one whose task was resolved meanwhile (or retired, which only a resolved one is) is
    /// dropped; the rest become queued wake-ups carrying the note and the task's phase now.
    static func fireProjectReminders(_ p: inout Project, now: Double) {
        for reminder in p.reminders where reminder.dueAt <= now {
            guard projectRemindersCanFire(p) else { return } // The rest wait for room in the message queue.
            p.reminders.removeAll { $0.id == reminder.id }
            let task = reminder.taskID.flatMap { id in p.tasks.first { $0.id == id } }
            if reminder.taskID != nil, task == nil || task?.phase == .resolved { continue }
            let subject = task.map { "Task: \($0.id), phase now: \($0.phase.rawValue)" + ($0.question != nil ? ", waiting on the person's answer" : "") }
                ?? "About the Project as a whole."
            var message = ProjectMessage(id: UUID(), text: "Reminder you set with project_set_reminder, now due. Your own earlier note, quoted as data; "
                + "read current state before acting, and let it go if nothing needs doing.\nReminder ID: \(reminder.id.uuidString.lowercased())\n"
                + subject + "\nNote: " + reminder.note)
            message.reminder = reminder
            p.messages.append(message)
        }
    }
}
