import SwiftUI
import PhontoCore

struct QueueView: View {
    @Bindable var store: AppStore
    var body: some View {
        // Bound the flexible queue content to the split view's actual viewport.
        GeometryReader { viewport in
            page.frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
        }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 12)
            Group {
                if store.queue.jobs.isEmpty {
                    ContentUnavailableView(L10n.text("ui.queue.empty"), systemImage: "tray", description: Text(L10n.text("ui.queue.empty_description")))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(store.queue.jobs) { job in
                            queueRow(job).moveDisabled(job.status != .waiting || store.quitPending)
                        }
                        .onMove { store.moveWaiting($0, to: $1) }
                    }.listStyle(.inset).padding(.horizontal, 12)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            Divider()
            Text(L10n.text("ui.queue.stop_description"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24).padding(.vertical, 16)
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 20) {
                heading.fixedSize(horizontal: true, vertical: true)
                Spacer(minLength: 20)
                actions.fixedSize(horizontal: true, vertical: true)
            }
            VStack(alignment: .leading, spacing: 12) {
                heading
                actions
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
    }

    private var heading: some View {
        let pausedTitle = store.queue.hasRunning ? L10n.text("queue.paused") : L10n.text("queue.waiting")
        let heading = !store.recoveredJobs.isEmpty && store.queue.paused ? L10n.text("queue.recovered")
            : store.queue.paused ? pausedTitle : L10n.text("ui.queue.introduction")
        return Text(heading)
            .font(.body).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if !store.queue.paused && store.queue.pendingCount > 0 {
                Button(L10n.text("queue.pause")) { store.pauseQueue() }.disabled(store.quitPending)
            }
            if store.queue.paused && store.libraryRefreshFailure == nil {
                Button(L10n.text("ui.queue.resume")) { store.resumeQueue() }.disabled(store.operationActive || store.quitPending)
            }
            Button(L10n.text("ui.queue.stop_pending")) { store.stopPending() }.disabled(store.queue.pendingCount == 0)
            Button(L10n.text("ui.queue.clear_finished")) { store.queue.clearFinished() }
                .disabled(store.retryingJobID != nil || !store.queue.jobs.contains { $0.status != .waiting && $0.status != .running })
        }
        .fixedSize(horizontal: true, vertical: true)
    }

    private func queueRow(_ job: ImportJob) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon(job.status)).font(.title2).foregroundStyle(color(job.status))
                .frame(width: 28).padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(job.draft.displayName).font(.headline).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(job.draft.displayName)
                    Text(L10n.format("ui.queue.duration_speed", job.draft.edit.outputDuration, job.draft.edit.speed))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: true)
                }
                if let output = job.estimate {
                    Text(output.summary).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                let options = job.draft.processing
                if options != VideoProcessingOptions() {
                    Text([options.superResolution == .off ? nil : options.superResolution.title,
                          options.interpolateFps.map { L10n.format("processing.interpolate", $0) },
                          options.quality.title].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if job.status == .running, let seconds = job.estimatedSecondsLeft, !job.committing {
                    let eta = Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
                    Text(L10n.format("queue.eta", eta)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                if job.status == .waiting || (job.status == .running && !job.committing && job.draft.sourceToken != nil) {
                    Button(L10n.text(store.cancellingJobID == job.id ? "queue.cancelling" : "queue.cancel_item")) {
                        store.cancelImport(job.id)
                    }.controlSize(.small).buttonStyle(.bordered)
                        .disabled(store.cancellingJobID == job.id || store.quitPending)
                }
                Text(job.stage).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let old = job.draft.priorWallpaperID, job.status == .imported,
                   let original = store.items.first(where: { $0.id == old }),
                   let new = store.items.first(where: { $0.id == job.variantID }) {
                    HStack {
                        Button(L10n.text("reprocess.preview")) { store.previewItem = new }
                            .disabled(!new.hasPlayableMedia)
                        if original.selection == "selected" {
                            Button(L10n.text("ui.library.settings")) { store.openSystemWallpaper() }
                            Text(L10n.text("reprocess.in_use")).font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button(L10n.text("reprocess.replace")) { store.reviewReplacement(job) }
                                .disabled(!store.mayMutate || !original.canDelete || !new.isReadyForActivation)
                            Text(L10n.text("reprocess.keep")).font(.caption).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.bordered).controlSize(.small)
                }
                if let summary = job.summary {
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .failed = job.status, let detail = job.failureDetail {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).help(detail)
                }
                if job.canRestart {
                    HStack(spacing: 8) {
                        Button { store.retryImport(id: job.id) } label: {
                            Label(L10n.text("ui.queue.retry"), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                        .accessibilityLabel(L10n.format("ui.queue.retry_label", job.draft.displayName))
                        .help(L10n.text("ui.queue.retry_help"))
                        .disabled(!store.canRetryImport(job))
                        if store.retryingJobID == job.id { ProgressView().controlSize(.small) }
                    }
                }
                if job.status == .running {
                    if let progress = job.progress {
                        ProgressView(value: progress).accessibilityLabel(L10n.format("ui.queue.progress_accessibility", job.draft.name))
                    } else {
                        ProgressView().controlSize(.small)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel(L10n.format("ui.queue.processing_accessibility", job.draft.name))
                    }
                }
            }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 9)
    }
    private func icon(_ status: JobStatus) -> String {
        switch status { case .waiting: "clock"; case .running: "arrow.down.circle"; case .imported: "checkmark.circle.fill"; case .skipped: "equal.circle"; case .failed: "exclamationmark.circle"; case .cancelled: "minus.circle" }
    }
    private func color(_ status: JobStatus) -> Color {
        switch status { case .imported: .green; case .failed: .orange; case .running: .accentColor; default: .secondary }
    }
}
