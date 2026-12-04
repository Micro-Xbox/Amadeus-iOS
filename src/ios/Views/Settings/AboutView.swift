import SwiftUI
import UIKit

struct AboutView: View {
    @State private var showFeedbackDialog = false

    private let appVersion: String = {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }()

    /// When this binary was built, from the executable's modification date.
    ///
    /// Exists because the version string alone cannot answer "is the fix I
    /// just shipped actually running on that device?" — CFBundleVersion is
    /// static across rebuilds, so an OTA install that silently didn't replace
    /// the app looks identical to one that did. That ambiguity has cost real
    /// debugging time on the test devices. Same source as the debug server's
    /// `buildDate`, but visible in Release too, where no debug server exists.
    /// [T-env-diagnostic-line] One line naming the RUNTIME environment, for
    /// bug reports.
    ///
    /// A macOS 27 rendering report cost a full round trip because nothing in
    /// the app said which environment it was: "Designed for iPad" (an
    /// unmodified iOS binary on Apple Silicon) and Mac Catalyst (UIKit bridged
    /// onto AppKit) look identical in a screenshot but share almost no
    /// rendering path, and the SDK release notes that explain a symptom apply
    /// to one and not the other. Guessing wrong sends the whole diagnosis down
    /// the wrong track.
    ///
    /// `isiOSAppOnMac` is the authoritative discriminator and is what
    /// distinguishes the two; `targetEnvironment(macCatalyst)` is resolved at
    /// COMPILE time, so it reports how this binary was built rather than where
    /// it is running — both are printed because the pair is what identifies
    /// the mode unambiguously.
    private let environmentLine: String = {
        let osv = ProcessInfo.processInfo.operatingSystemVersion
        let os = "\(osv.majorVersion).\(osv.minorVersion).\(osv.patchVersion)"
        let idiom: String = switch UIDevice.current.userInterfaceIdiom {
        case .phone: "phone"
        case .pad: "pad"
        case .mac: "mac"
        case .tv: "tv"
        case .carPlay: "carPlay"
        case .vision: "vision"
        default: "unspecified"
        }
        #if targetEnvironment(macCatalyst)
        let built = "catalyst"
        #else
        let built = "ios"
        #endif
        let onMac = ProcessInfo.processInfo.isiOSAppOnMac
        // "iOSAppOnMac" is Designed for iPad; "catalyst" built + not
        // isiOSAppOnMac is a true Catalyst run; otherwise a real device.
        let mode = onMac ? "iOSAppOnMac" : (built == "catalyst" ? "catalyst" : "device")
        return "\(mode) · \(idiom) · OS \(os) · built:\(built)"
    }()

    private let buildDate: String = {
        guard let url = Bundle.main.executableURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mod = attrs[.modificationDate] as? Date
        else { return "unknown" }
        let fmt = DateFormatter()
        // Local time, seconds included: this gets compared by eye against the
        // timestamp of a build that just finished.
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt.string(from: mod)
    }()

    var body: some View {
        List {
            // MARK: - Header
            Section {
                VStack(spacing: 8) {
                    if let icon = UIImage(named: "AppIcon60x60") ?? UIImage(named: "AppIcon") {
                        Image(uiImage: icon)
                            .resizable()
                            .frame(width: 80, height: 80)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18)
                                    .stroke(Color(UIColor.separator), lineWidth: 0.5)
                            )
                    }
                    Text("Amadeus")
                        .font(.title2.bold())
                    Text("Powered by OpenMinis")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("Version \(appVersion)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Built \(buildDate)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        // Selectable so it can be copied into a bug report.
                        .textSelection(.enabled)
                    // [T-env-diagnostic-line] Sits with the build date because
                    // it answers the same question — "what exactly is running?"
                    // — and gets copied into the same bug reports.
                    Text(environmentLine)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                    Text("本项目基于 OpenMinis 构建，并在端侧语音推理、角色记忆检索与实时形象渲染中基于或借鉴了以下优秀的开源项目与工具。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .listRowBackground(Color.clear)
            }

            // MARK: - OpenMinis
            Section("OpenMinis") {
                AcknowledgementLinkRow(
                    title: "OpenMinis",
                    subtitle: "OpenMinis/OpenMinis · 全端侧本地隐私 iOS Agent 运行时与终端沙盒底座",
                    urlString: "https://github.com/OpenMinis/OpenMinis"
                )
                Link(destination: URL(string: "https://openminis.github.io/privacy-policy.html")!) {
                    HStack {
                        Label {
                            Text("Privacy Policy")
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "hand.raised")
                                .foregroundStyle(.teal)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    showFeedbackDialog = true
                } label: {
                    HStack {
                        Label {
                            Text("Feedback")
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "bubble.left.and.bubble.right.fill")
                                .foregroundStyle(.indigo)
                        }
                        Spacer()
                    }
                }
                .confirmationDialog("Feedback", isPresented: $showFeedbackDialog, titleVisibility: .visible) {
                    Button("Report a Bug / Feedback (GitHub)") {
                        if let url = Self.makeBugReportURL() { UIApplication.shared.open(url) }
                    }
                    Button("Cancel", role: .cancel) {}
                }
            }

            // MARK: - Speech Synthesis & On-Device Porting
            Section("本地语音合成与端侧移植") {
                AcknowledgementLinkRow(
                    title: "gsv-apple (GSVKit)",
                    subtitle: "Tina-KameHame/gsv-apple · MIT · Apple Silicon Core ML GPT-SoVITS 离线流式推理框架与 VoiceBundle 导出工具。",
                    urlString: "https://github.com/Tina-KameHame/gsv-apple"
                )
                AcknowledgementLinkRow(
                    title: "GPT-SoVITS",
                    subtitle: "RVC-Boss/GPT-SoVITS · MIT · 提供高表现力少样本语音合成架构（本应用不随包分发语音权重，支持用户在设置中自行导入 .gsvbundle）。",
                    urlString: "https://github.com/RVC-Boss/GPT-SoVITS"
                )
                AcknowledgementLinkRow(
                    title: "Open JTalk & MeCab & naist-jdic",
                    subtitle: "r9y9/open_jtalk · BSD / Modified BSD · 提供原生日语分词、读音与韵律前端支持。",
                    urlString: "https://github.com/r9y9/open_jtalk"
                )
                AcknowledgementLinkRow(
                    title: "pyopenjtalk",
                    subtitle: "r9y9/pyopenjtalk · MIT · 原生日语文本预处理与声调标注参考。",
                    urlString: "https://github.com/r9y9/pyopenjtalk"
                )
                AcknowledgementLinkRow(
                    title: "Apple coremltools",
                    subtitle: "apple/coremltools · BSD-3-Clause · 提供端侧 Core ML 有状态缓存与计算图编译工具链。",
                    urlString: "https://github.com/apple/coremltools"
                )
                AcknowledgementLinkRow(
                    title: "GPT-SoVITS-ANE",
                    subtitle: "baicai-1145/GPT-SoVITS-ANE · 社区移植思路致谢",
                    urlString: "https://github.com/baicai-1145/GPT-SoVITS-ANE"
                )
                AcknowledgementLinkRow(
                    title: "FluidAudio",
                    subtitle: "FluidInference/FluidAudio · 社区移植思路致谢",
                    urlString: "https://github.com/FluidInference/FluidAudio"
                )
                AcknowledgementLinkRow(
                    title: "VOICEVOX",
                    subtitle: "VOICEVOX/voicevox · 社区移植思路致谢",
                    urlString: "https://github.com/VOICEVOX/voicevox"
                )
            }

            // MARK: - Character Memory Retrieval (RAG)
            Section("角色记忆检索 (RAG)") {
                AcknowledgementLinkRow(
                    title: "intfloat/multilingual-e5-small",
                    subtitle: "MIT · 提供端侧多语言语义向量编码底座（本应用不随包分发模型权重或原作逐字剧本，支持用户在设置中自行导入外部知识包）。",
                    urlString: "https://huggingface.co/intfloat/multilingual-e5-small"
                )
                AcknowledgementLinkRow(
                    title: "FrancescoCaracciolo/Amadeus",
                    subtitle: "提供早期社区 Amadeus Web 端原型启发。",
                    urlString: "https://github.com/FrancescoCaracciolo/Amadeus"
                )
            }

            // MARK: - Live2D & Visual Rendering
            Section("Live2D 与视觉渲染") {
                VStack(alignment: .leading, spacing: 3) {
                    Text("角色原案：huke")
                        .font(.body)
                        .foregroundStyle(.primary)
                    Text("《命运石之门》牧濑红莉栖角色设计。本应用仅内置纯程序化动态背景，不随包分发角色模型或专有 Cubism Core；用户可在设置中自行导入外部 Live2D 角色包。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)

                AcknowledgementLinkRow(
                    title: "PixiJS",
                    subtitle: "pixijs/pixijs · MIT · 提供 WebGL 场景渲染支持。",
                    urlString: "https://github.com/pixijs/pixijs"
                )
                AcknowledgementLinkRow(
                    title: "pixi-live2d-display",
                    subtitle: "guansss/pixi-live2d-display · MIT · 提供 WebGL 场景、模型驱动与物理形变运算支持。",
                    urlString: "https://github.com/guansss/pixi-live2d-display"
                )
                AcknowledgementLinkRow(
                    title: "Live2D Cubism Core",
                    subtitle: "Live2D Inc. · 专有运行库（不随本应用分发），用户导入外部 Live2D 角色包时自行提供。",
                    urlString: "https://www.live2d.com/"
                )
            }

            // MARK: - Original Work Tribute
            Section("原作致敬") {
                Text("《命运石之门》(STEINS;GATE) 系列世界观、牧濑红莉栖角色及「Amadeus」设定版权归 MAGES. / Chiyomaru Studio / Nitroplus 所有。本项目仅作个人技术学习与非商业同人致敬。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
            }
        }
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Feedback URLs

    /// Build the GitHub Issue URL with a bug-report / feedback template
    /// pre-filled with platform / OS / app / device info.
    private static func makeBugReportURL() -> URL? {
        let bundle = Bundle.main
        let appVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let iosVersion = UIDevice.current.systemVersion
        let device = machineIdentifier()

        let body = """
        ## 📝 Problem Summary

        <!-- Briefly describe the issue you encountered -->


        ## 📱 Basic Information

        | Field | Value |
        |-------|-------|
        | Platform | iOS |
        | OS Version | iOS \(iosVersion) |
        | Amadeus Version | \(appVersion) (build \(build)) |
        | Device Model | \(device) |

        ## 🔁 Steps to Reproduce

        1.
        2.
        3.

        ## ❌ Error Details

        ```
        paste error here
        ```

        ## ✅ Expected Behavior



        ## 🗂️ Additional Information

        """

        var components = URLComponents(string: "https://github.com/Tina-KameHame/Amadeus-iOS/issues/new")
        components?.queryItems = [
            URLQueryItem(name: "title", value: "[Bug] "),
            URLQueryItem(name: "body", value: body),
        ]
        return components?.url
    }

    /// Returns the hardware model identifier, e.g. "iPhone16,2".
    /// `UIDevice.current.model` returns the generic "iPhone" / "iPad" and
    /// isn't useful in a bug report, so we fall back to utsname.
    private static func machineIdentifier() -> String {
        var sys = utsname()
        uname(&sys)
        let id = withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
        return id.isEmpty ? UIDevice.current.model : id
    }
}

private struct AcknowledgementLinkRow: View {
    let title: String
    let subtitle: String
    let urlString: String

    var body: some View {
        Link(destination: URL(string: urlString)!) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.body)
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Image(systemName: "arrow.up.right.square")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 3)
            }
            .padding(.vertical, 2)
        }
    }
}
