import SwiftUI
import UIKit

struct SampleBufferRepresentable: UIViewRepresentable {
    let onReady: (SampleBufferView) -> Void

    func makeUIView(context: Context) -> SampleBufferView {
        let v = SampleBufferView()
        onReady(v)
        return v
    }

    func updateUIView(_ uiView: SampleBufferView, context: Context) {}
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 14) {
                        Button {
                            if model.isRecording { model.stop() } else { model.start() }
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(model.isRecording ? Color.red : Color.accentColor)
                                    .frame(width: 96, height: 96)
                                Image(systemName: model.isRecording ? "stop.fill" : "mic.fill")
                                    .font(.system(size: 34, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(model.busy)

                        Text(model.isRecording ? "录音中 " + timeText : model.status)
                            .font(.subheadline)
                            .foregroundStyle(model.isRecording ? .red : .secondary)
                        if model.busy { ProgressView() }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                } footer: {
                    Text("点上面开始录音，退到别的 App 后，屏幕上会留一个画中画小窗；轻点屏幕上的浮球开始录音，长按浮球停止并把文字放进剪贴板；全程不用切 App。开了「说完自动停」后，停口 1.3 秒也会自动结束。")
                }

                Section {
                    if model.result.isEmpty {
                        Text("（还没有结果）").foregroundStyle(.secondary)
                    } else {
                        Text(model.result).textSelection(.enabled)
                        Button("再复制一次") {
                            UIPasteboard.general.string = model.result
                            model.status = "已复制到剪贴板"
                        }
                    }
                } header: {
                    Text("识别结果")
                }

                Section {
                    Toggle("麦克风常开（后台能直接录）", isOn: $model.alwaysMic)
                } footer: {
                    Text("打开后 App 在前台时就把输入流开起来并一直保持，所以状态栏的麦克风指示会常亮；这是 iOS 16 允许后台录音的唯一办法。关掉之后只有在 App 里点录音才能用，浮球在别处会提示“麦克风打不开”。")
                }

                Section {
                    Button("运行自检（录音权限/会话全测一遍）") {
                        model.selfTest()
                    }
                    Button("测试网关（看哪条路径通）") {
                        model.probeGateway()
                    }
                    Label("本地接口 http://127.0.0.1:8765  状态 \(model.phase)", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.footnote)
                    Button("读剪贴板（诊断）") {
                        model.readClipboard()
                    }
                    Button("复制全部日志") {
                        UIPasteboard.general.string = model.logText
                    }
                } footer: {
                    Text("会依次尝试 4 种音频会话配置 + 一条 AVAudioEngine 采集路径，结果写进下面的日志。")
                }

                Section {
                    HStack {
                        Circle()
                            .fill(model.hudOn ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(model.hudOn ? "悬浮球已拉起" : "悬浮球未启动")
                        Spacer()
                        Button("显示悬浮球") { model.bootHUD(forceShow: true) }
                            .buttonStyle(.borderless)
                        Button("结束悬浮球") { model.killHUD() }
                            .buttonStyle(.borderless)
                            .foregroundColor(.red)
                    }
                    Toggle(isOn: $model.autoInject) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("转写完自动插入到输入框")
                            Text("关闭则只放进剪贴板，等你长按粘贴（手动粘贴不弹权限）")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                } footer: {
                    Text("球浮在所有 App 之上：轻点开始录音，长按停止并转写，可拖动换位置。若球没反应，先回到这个 App 让后台保活重新接上。")
                }

                Section {
                    Toggle("说完自动停（停口 1.3 秒结束）", isOn: $model.autoStopOnSilence)
                } footer: {
                    Text("关掉它就只能手动停：音量键 / 连点两下球心 / ✕ 关小窗。")
                }

                Section {
                    TextField("http://192.168.1.253:8082", text: $model.baseURL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("Token（没开鉴权留空）", text: $model.token)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("语言，如 zh；留空自动", text: $model.language)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("保存") { model.saveConfig() }
                } header: {
                    Text("网关")
                } footer: {
                    Text("只填主机和端口，路径会自动补成 /v1/audio/transcriptions。")
                }

                Section {
                    Text("设置 → 通用 → 键盘 → 键盘 → 添加新键盘 → 选「语音键盘」")
                    Text("点进「语音键盘」，打开「允许完全访问」（不开就没有网络权限）")
                    Text("任意输入框点地球键切过去：点麦克风说话，再点一下出字，直接写进光标处")
                } header: {
                    Text("语音键盘（键盘扩展）")
                } footer: {
                    Text("这条不碰剪贴板，所以不会弹「是否允许粘贴」。录音还是悬浮球在做，用之前先在后台把球拉起来。键盘上的 ⌫ 可长按连删，「清空」删掉整段文字。")
                }

                Section {
                    Text("1. 快捷指令里用「获取 URL 内容」（不是「打开 URL」）：GET http://127.0.0.1:8765/start")
                    Text("2. 说完话点悬浮球停止，等球回到灰色（转写完成）。")
                    Text("3. 再用「获取 URL 内容」请求 /wait（等转写结果直接返回），拿到文字后「拷贝到剪贴板」。")
                    Text("4. 最后再加一步「获取 URL 内容」请求 /inject：悬浮球会替你按一次 ⌘V，文字直接落进当前输入框。")
                    Text("5. 想绑定到轻点背面：设置 → 辅助功能 → 触控 → 轻点背面 → 轻点两下 → 选这个快捷指令。")
                    Text("为什么不是「打开 URL」：那会跳去浏览器，而且拿不到返回值；/last 的正文只有「获取 URL 内容」能读到。")
                } header: {
                    Text("怎么用")
                }

                Section {
                    ScrollView {
                        Text(model.logText.isEmpty ? Log.read() : model.logText)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 150)
                    HStack {
                        Button("刷新") { model.refreshLog() }
                        Button("复制日志") { UIPasteboard.general.string = Log.read() }
                        Button("清空") { Log.clear(); model.refreshLog() }
                    }
                } header: {
                    Text("日志")
                }
            }
            .navigationTitle("语音键盘")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("取消") { model.cancel() }
                        .disabled(!model.isRecording)
                }
            }
            .background(
                // 承载 PiP 画面的图层，必须真的挂在视图层级里，否则 PiP 起不来
                SampleBufferRepresentable { view in
                    model.attachPiPView(view)
                }
                .frame(width: 44, height: 25)
                .opacity(0.02)
                .allowsHitTesting(false)
            )
            .onAppear { model.refreshLog() }
        }
    }

    private var timeText: String {
        let s = Int(model.elapsed)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}