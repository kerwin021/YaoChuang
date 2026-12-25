import ConnectionKit
import SwiftUI

struct RDPResolutionMenu: View {
  @Binding var selection: RDPSize
  var body: some View {
    Menu {
      ForEach(RDPSize.groups) { group in
        Section(group.title) {
          ForEach(group.sizes, id: \.self) { size in
            Button {
              selection = size
            } label: {
              HStack {
                Text(size.rawValue)
                if selection == size { Spacer(); Image(systemName: "checkmark") }
              }
            }
          }
        }
      }
    } label: {
      HStack(spacing: 6) {
        Text(selection.rawValue)
        Image(systemName: "chevron.up.chevron.down").font(.caption2)
      }
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
  }
}

struct WindowsLogin: View {
  @ObservedObject var model: Connections
  @State private var username = ""
  @State private var password = ""
  @State private var resolution = RDPSize.retina2880
  @State private var accelerated = true
  @FocusState private var focus: Field?
  private enum Field { case user, password }
  private var valid: Bool { !username.isEmpty && !password.isEmpty }
  private func login() {
    guard valid else { return }
    model.loginWindows(
      user: username, password: password, resolution: resolution, accelerated: accelerated)
    password = ""
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label("登录 Windows", systemImage: "display").font(.title2.bold())
      Text(model.input).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      VStack(alignment: .leading, spacing: 10) {
        TextField("用户名或 域名\\用户名", text: $username)
          .focused($focus, equals: .user)
          .onChange(of: username) { previous, _ in
            if let saved = model.windowsCredentials(for: model.input),
              previous == saved.user, password == saved.password {
              password = ""
            }
          }
          .onSubmit { focus = .password }
        SecureField("Windows 账户密码", text: $password)
          .focused($focus, equals: .password).onSubmit { login() }
      }.textFieldStyle(.roundedBorder).controlSize(.large)
      HStack {
        Text("桌面分辨率")
        Spacer()
        RDPResolutionMenu(selection: $resolution).frame(width: 190, alignment: .trailing)
      }
      Toggle("启用图形加速", isOn: $accelerated)
        .help("优先使用 RDP 图形管线和 H.264。遇到黑屏或显示异常时可关闭，改用兼容模式。")
      Text("请使用账户密码，不能使用 Windows Hello PIN。登录成功后，账号和密码仅在本次运行中缓存，退出遥窗即清空。连接后远端屏幕可能锁定。")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if let error = model.error { Text(error).font(.callout).foregroundStyle(.red) }
      HStack {
        Button("取消") {
          model.needsCode = false
          model.error = nil
        }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("连接") { login() }.keyboardShortcut(.defaultAction).disabled(!valid)
      }
    }.padding(26).frame(width: 390).onAppear {
      let saved = model.windowsCredentials(for: model.input)
      username = saved?.user ?? ""
      password = saved?.password ?? ""
      focus = saved == nil ? .user : .password
    }.onDisappear {
      password = ""
      username = ""
    }
  }
}

struct CertificatePrompt: View {
  let cert: RDPCertificate
  let confirm: (Bool) -> Void
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label("核对 Windows 证书", systemImage: "exclamationmark.shield")
        .font(.title2.bold())
      Text(cert.host).font(.headline).lineLimit(2)
      Text("macOS 无法验证这台电脑的身份。请通过可信渠道核对下方指纹，无法确认时请取消。")
        .fixedSize(horizontal: false, vertical: true)
      VStack(alignment: .leading, spacing: 8) {
        Text("SHA-256 证书指纹").font(.caption).foregroundStyle(.secondary)
        Text(cert.fingerprint).font(.system(size: 12, design: .monospaced))
          .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
      }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.secondary.opacity(0.08), in: .rect(cornerRadius: 10))
      HStack {
        Button("取消") { confirm(false) }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("已核对，仅信任本次") { confirm(true) }
      }
    }.padding(26).frame(width: 416).interactiveDismissDisabled()
  }
}
