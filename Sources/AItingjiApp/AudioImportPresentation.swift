import AItingjiCore
import Foundation

enum AudioImportFailureAction: Equatable {
    case reselectAudio
    case continueProcessing
}

struct AudioImportPresentation: Equatable {
    let stageText: String
    let detailText: String?
    let progress: Double?
    let failureAction: AudioImportFailureAction?
    let warningText: String?
    let errorText: String?

    static func make(
        job: AudioImportJob,
        mergeProgress: AudioImportMergeProgress? = nil,
        damagedJobError: String? = nil
    ) -> AudioImportPresentation {
        let stageText: String
        let detail: String?
        let progress: Double?
        let failureAction: AudioImportFailureAction?
        switch job.stage {
        case .preparing:
            stageText = "正在准备并合并录音"
            if let mergeProgress {
                detail = "正在处理第 \(mergeProgress.currentPartIndex + 1) 个音频 · 已合并 \(formatDuration(mergeProgress.completedDurationMs)) / \(formatDuration(mergeProgress.totalDurationMs))"
                progress = fraction(mergeProgress.completedDurationMs, mergeProgress.totalDurationMs)
            } else {
                detail = "正在检查音频文件"
                progress = nil
            }
            failureAction = nil
        case .transcribing:
            stageText = "正在转写录音"
            let totalDuration = job.parts.reduce(0) { $0 + $1.durationMs }
            let totalChunks = totalDuration > 0 ? (totalDuration + max(1, job.chunkDurationMs) - 1) / max(1, job.chunkDurationMs) : 0
            if totalChunks > 0 {
                let completed = min(job.nextChunkIndex, totalChunks)
                detail = "已处理 \(completed) / \(totalChunks) 个窗口"
                progress = Double(completed) / Double(totalChunks)
            } else {
                detail = "正在准备转写窗口"
                progress = nil
            }
            failureAction = nil
        case .speakerProcessing:
            stageText = "正在处理说话人"
            detail = nil
            progress = nil
            failureAction = nil
        case .generatingMinutes:
            stageText = "正在生成会议纪要"
            detail = nil
            progress = nil
            failureAction = nil
        case .completed:
            stageText = "导入已完成"
            detail = nil
            progress = 1
            failureAction = nil
        case .failed:
            stageText = "音频导入失败"
            detail = nil
            progress = nil
            failureAction = job.failedStage == .preparing ? .reselectAudio : .continueProcessing
        }
        return AudioImportPresentation(
            stageText: stageText,
            detailText: detail,
            progress: progress,
            failureAction: failureAction,
            warningText: job.warningMessage,
            errorText: damagedJobError ?? job.errorMessage
        )
    }

    static func damagedJob(error: String) -> AudioImportPresentation {
        AudioImportPresentation(
            stageText: "导入任务无法读取",
            detailText: nil,
            progress: nil,
            failureAction: nil,
            warningText: nil,
            errorText: error
        )
    }

    private static func fraction(_ completed: Int, _ total: Int) -> Double? {
        guard total > 0 else { return nil }
        return min(1, max(0, Double(completed) / Double(total)))
    }

    private static func formatDuration(_ milliseconds: Int) -> String {
        AudioImportPresentationDuration.format(milliseconds)
    }
}

enum AudioImportPresentationDuration {
    static func format(_ milliseconds: Int) -> String {
        let safeMilliseconds = max(0, milliseconds)
        if safeMilliseconds < 10_000 {
            let tenths = (safeMilliseconds + 50) / 100
            let totalSeconds = tenths / 10
            let minutes = totalSeconds / 60
            let seconds = totalSeconds % 60
            let fraction = tenths % 10
            return String(format: "%02d:%02d.%d", minutes, seconds, fraction)
        }

        let seconds = safeMilliseconds / 1_000
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        let remainder = seconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainder)
        }
        return String(format: "%02d:%02d", minutes, remainder)
    }
}
