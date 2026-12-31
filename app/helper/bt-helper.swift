// bt-helper — BloodTrans 的 Apple Translation helper（Swift）。
// 模式：
//   bloodtrans-helper <source> <target> [--status-only]
//     stdin 读文本，stdout 出译文，stderr 出状态。
//     退出码 0 成功 / 2 语言包未装(supported) / 3 unsupported / 1 失败 / 64 usage
//   bloodtrans-helper --download <source> <target>
//     开小窗用 SwiftUI .translationTask 会话 prepareTranslation()，
//     触发系统语言包下载 sheet（installedSource 会话无此能力）。
// 直译用 TranslationSession(installedSource:target:)（macOS 26+），
// 语言包已装时完全离线。
import AppKit
import Foundation
import SwiftUI
import Translation

func eprint(_ s: String) {
    FileHandle.standardError.write(Data((s + "\n").utf8))
}

func lang(_ id: String) -> Locale.Language { Locale.Language(identifier: id) }

func statusCode(_ source: String, _ target: String) async -> Int32 {
    let st = await LanguageAvailability().status(from: lang(source), to: lang(target))
    switch st {
    case .installed:
        eprint("status \(source)->\(target): installed")
        return 0
    case .supported:
        eprint("status \(source)->\(target): supported (not installed)")
        return 2
    case .unsupported:
        eprint("status \(source)->\(target): unsupported")
        return 3
    @unknown default:
        eprint("status \(source)->\(target): unknown")
        return 1
    }
}

func translate(_ source: String, _ target: String) async -> Int32 {
    let code = await statusCode(source, target)
    if code != 0 { return code }
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let text = String(data: data, encoding: .utf8) ?? ""
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        eprint("empty input")
        return 1
    }
    if #available(macOS 26.0, *) {
        do {
            let session = TranslationSession(installedSource: lang(source), target: lang(target))
            let response = try await session.translate(text)
            print(response.targetText)
            return 0
        } catch {
            eprint("translate error: \(error)")
            return 1
        }
    } else {
        eprint("Apple Translation direct session requires macOS 26+")
        return 1
    }
}

// ---- 下载语言包窗口（SwiftUI translationTask 会话可请求下载） ----
final class DownloadModel: ObservableObject {
    @Published var message = "正在准备 Apple 翻译语言包…\n系统如弹出下载确认，请点下载。"
    @Published var done = false
    @Published var success = false
}

struct DownloadView: View {
    let config: TranslationSession.Configuration
    @ObservedObject var model: DownloadModel
    var body: some View {
        VStack(spacing: 14) {
            Text("BloodTrans").font(.headline)
            Text(model.message)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            if !model.done {
                ProgressView()
            } else {
                Button("关闭") { NSApp.terminate(nil) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 380, height: 200)
        .translationTask(config) { session in
            do {
                try await session.prepareTranslation()
                await MainActor.run {
                    model.message = "语言包已就绪，Apple 本地引擎可离线翻译。"
                    model.done = true
                    model.success = true
                }
                // 成功后自动关闭并以 0 退出，让主 app 刷新状态
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                await MainActor.run { exit(0) }
            } catch {
                await MainActor.run {
                    model.message = "下载未完成：\(error.localizedDescription)\n也可在系统设置→通用→语言与地区→翻译语言里手动下载。"
                    model.done = true
                    model.success = false
                }
            }
        }
    }
}

func download(_ source: String, _ target: String) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let model = DownloadModel()
    let config = TranslationSession.Configuration(
        source: lang(source), target: lang(target))
    let hosting = NSHostingView(rootView: DownloadView(config: config, model: model))
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 380, height: 200),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.title = "下载 Apple 翻译语言包"
    window.contentView = hosting
    window.center()
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    app.run()
    exit(model.success ? 0 : 1)
}

@main
struct Main {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.count == 3, args[0] == "--download" {
            download(args[1], args[2])
        }
        guard args.count >= 2 else {
            eprint("usage: bloodtrans-helper <source> <target> [--status-only] | --download <source> <target>")
            exit(64)
        }
        if args.count >= 3, args[2] == "--status-only" {
            exit(await statusCode(args[0], args[1]))
        }
        exit(await translate(args[0], args[1]))
    }
}
