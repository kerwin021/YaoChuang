import ConnectionKit
import SwiftUI

let blue = Color(red: 0.10, green: 0.40, blue: 0.95)

struct Home: View {
  @ObservedObject var model: Connections
  @Environment(\.colorScheme) private var theme
  @FocusState private var editing: Bool
  @State private var network = false
  @State private var guide = false
  @State private var confirmClear = false
  @State private var hover = false

  private static let artwork = Bundle.main.url(forResource: "Desktops", withExtension: "png")
    .flatMap { NSImage(contentsOf: $0) }

  private var homeHeight: CGFloat {
    // Allow room for the native toolbar, menu bar and Dock on smaller screens.
    min(860, max(480, (NSScreen.main?.visibleFrame.height ?? 940) - 76))
  }

  var body: some View {
    let spacious = homeHeight >= 700
    VStack(spacing: 0) {
      Group {
        if let art = Self.artwork {
          Image(nsImage: art).resizable().interpolation(.high)
        } else {
          Image(systemName: "macbook.and.applewatch").font(.system(size: 62)).foregroundStyle(blue)
        }
      }
      .frame(width: spacious ? 184 : 150, height: spacious ? 113 : 92)
      .padding(.top, spacious ? 38 : 12)
      .accessibilityHidden(true)
      Text(model.useRDP ? "连接 Windows 电脑" : "连接远程 Mac").font(.system(size: 25, weight: .semibold))
        .padding(.top, spacious ? 18 : 9)
      VStack(spacing: 0) {
        Picker(
          "连接方式",
          selection: Binding(
            get: { model.mode },
            set: { value in
              if value != model.mode {
                model.error = nil
                if model.input.contains("://") { model.input = "" }
                model.mode = value
                editing = true
              }
            })
        ) {
          ForEach(ConnectionMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
          .disabled(model.busy || model.viewing).padding(.top, spacious ? 28 : 18)
        inputBar.padding(.top, spacious ? 16 : 12)
        connectButton.padding(.top, spacious ? 16 : 12)
        status.frame(height: spacious ? 56 : 43)
      }.padding(.horizontal, 38)
      Divider().opacity(0.65)
      VStack(spacing: 0) {
        tabs.frame(height: spacious ? 60 : 50)
        devices.frame(maxHeight: .infinity)
      }
      .padding(.horizontal, 28)
      .padding(.bottom, 14)
      .background(theme == .dark ? Color.white.opacity(0.025) : Color.black.opacity(0.017))
    }
    .frame(width: 464, height: homeHeight)
    .disabled(model.restarting)
    .toolbar {
      ToolbarItem(placement: .automatic) { Spacer() }
      ToolbarItem(placement: .automatic) {
        Button("共享") { model.sharing = true }
          .help("共享此 Mac")
          .disabled(model.busy || model.viewing || model.restarting)
      }
    }
    .background {
      ZStack(alignment: .top) {
        theme == .dark ? Color(white: 0.115) : Color.white
        LinearGradient(
          colors: [blue.opacity(theme == .dark ? 0.16 : 0.08), .clear],
          startPoint: .top, endPoint: .bottom
        ).frame(height: spacious ? 258 : 206)
      }.ignoresSafeArea()
    }
    .onReceive(NotificationCenter.default.publisher(for: .guide)) { _ in guide = true }
    .sheet(isPresented: $guide) { Guide(mode: model.mode) }
    .sheet(isPresented: $model.sharing) { Share() }
    .sheet(item: $model.certificate) { cert in
      CertificatePrompt(cert: cert, confirm: model.confirmCertificate)
    }
    .sheet(isPresented: $model.needsCode, onDismiss: { model.pairingCode = "" }) {
      if model.useRDP {
        WindowsLogin(model: model)
      } else {
        VStack(alignment: .leading, spacing: 16) {
          Text(model.useVNC ? "输入 VNC 密码" : "输入 4 位邀请码").font(.title2.bold())
          Text(model.input).foregroundStyle(.secondary).lineLimit(1)
          if model.useVNC {
            Text("请使用对方在「屏幕共享」中设置的独立 VNC 密码，切勿填写 Mac 登录密码。").fixedSize(
              horizontal: false, vertical: true)
            SecureField("独立 VNC 密码，最多 8 位", text: $model.pairingCode)
              .textFieldStyle(.roundedBorder).controlSize(.large).onSubmit { model.submitCode() }
            Label("标准 VNC 不加密画面和按键，建议通过加密 VPN 使用。", systemImage: "lock.open")
              .font(.callout).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
          } else {
            TextField("4 位数字", text: $model.pairingCode)
              .font(.system(size: 24, weight: .medium, design: .monospaced))
              .multilineTextAlignment(.center).textFieldStyle(.roundedBorder).controlSize(.large)
              .onChange(of: model.pairingCode) { _, value in
                model.error = nil
                model.pairingCode = value.trimmingCharacters(in: .whitespacesAndNewlines)
                  .folding(options: .widthInsensitive, locale: nil)
              }
              .onSubmit { if Invitation.isValid(model.pairingCode) { model.submitCode() } }
            Text("请输入另一台 Mac 点「共享」后生成的 4 位数字。")
              .font(.callout).foregroundStyle(.secondary).fixedSize(
                horizontal: false, vertical: true)
          }
          if let error = model.error { Text(error).foregroundStyle(.red).font(.callout) }
          HStack {
            Button("取消") {
              model.needsCode = false
              model.error = nil
            }.keyboardShortcut(.cancelAction)
            Spacer()
            Button(model.useVNC ? "连接并控制" : "连接") { model.submitCode() }.keyboardShortcut(
              .defaultAction
            ).disabled(!model.useVNC && !Invitation.isValid(model.pairingCode))
          }
        }.padding(26).frame(width: 370)
      }
    }
    .onChange(of: model.mode) { _, _ in
      if model.useRDP { network = false }
      if network { model.browse(true) }
    }
    .onChange(of: network) { _, choice in model.browse(choice) }
    .onDisappear {
      model.browse(false)
      model.cancel()
    }
    .onAppear { editing = true }
    .alert("清空遥窗的最近连接？", isPresented: $confirmClear) {
      Button("取消", role: .cancel) {}
      Button("清空", role: .destructive) { model.remove() }
    } message: {
      Text("将移除设备名称和地址，并清空本次运行中缓存的 Windows 账号和密码。")
    }
  }

  private var inputBar: some View {
    HStack(spacing: 10) {
      Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
      TextField(
        model.useRDP
          ? "输入 IP、电脑名称或 rdp:// 地址" : (model.useVNC ? "输入 IP、主机名或 vnc:// 地址" : "粘贴邀请，或输入 IP / 主机名"),
        text: Binding(
          get: { model.input },
          set: {
            model.editAddress($0)
          })
      )
      .textFieldStyle(.plain)
      .focused($editing)
      .onSubmit { model.connect(model.input) }
      .disableAutocorrection(true)
      .accessibilityLabel("远程电脑的地址")
      let empty = model.input.isEmpty
      Button {
        model.error = nil
        if empty {
          if let text = NSPasteboard.general.string(forType: .string) {
            if text.contains("@") {
              model.error = AddressError.credentials.localizedDescription
            } else {
              model.editAddress(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
          } else {
            model.error = "剪贴板里没有文本。"
          }
        } else {
          model.input = ""
        }
        editing = true
      } label: {
        Image(systemName: empty ? "doc.on.clipboard" : "xmark.circle.fill")
          .foregroundStyle(.secondary)
          .frame(width: 22, height: 28)
      }.buttonStyle(.plain).help(empty ? "粘贴地址" : "清除").accessibilityLabel(empty ? "粘贴地址" : "清除")
    }
    .font(.system(size: 15))
    .padding(.horizontal, 14)
    .frame(height: 46)
    .background(Color.primary.opacity(0.035), in: .rect(cornerRadius: 12))
    .overlay {
      RoundedRectangle(cornerRadius: 12)
        .strokeBorder(
          model.error != nil
            ? .red.opacity(0.7) : (editing ? blue.opacity(0.85) : .secondary.opacity(0.25)),
          lineWidth: editing ? 1.5 : 1)
    }
    .contentShape(.rect)
    .onTapGesture { editing = true }
    .disabled(model.busy || model.viewing)
  }

  private var connectButton: some View {
    Button {
      if model.viewing {
        model.end()
      } else if model.busy {
        model.cancel()
      } else {
        model.connect(model.input)
        editing = true
      }
    } label: {
      HStack(spacing: 8) {
        if model.busy { ProgressView().controlSize(.small).colorScheme(.dark) }
        Text(model.viewing ? "断开连接" : (model.busy ? model.progress + " · 取消" : "连接")).font(
          .system(size: 16, weight: .semibold))
        if !model.busy && !model.viewing {
          Image(systemName: "arrow.right").font(.system(size: 14, weight: .semibold))
        }
      }
      .foregroundStyle(.white)
      .frame(maxWidth: .infinity).frame(height: 44)
      .background(
        LinearGradient(colors: [blue.opacity(0.92), blue], startPoint: .top, endPoint: .bottom),
        in: .rect(cornerRadius: 12)
      )
      .brightness(hover ? 0.045 : 0)
      .shadow(color: blue.opacity(0.16), radius: 5, y: 3)
      .contentShape(.rect)
    }.buttonStyle(.plain).onHover { hover = $0 }
  }

  @ViewBuilder private var status: some View {
    if let error = model.error {
      Text(error).font(.system(size: 12)).foregroundStyle(.red)
    } else if model.viewing {
      Label(
        model.useVNC ? "VNC 已连接 · 传输未加密" : "桌面已在遥窗中打开",
        systemImage: model.useVNC ? "lock.open" : "lock.fill"
      ).font(.callout).foregroundStyle(.secondary)
    } else {
      Button {
        guide = true
      } label: {
        HStack(spacing: 5) {
          Image(systemName: model.useVNC ? "info.circle" : "highdefinition").font(.system(size: 15))
          Text(
            model.useRDP
              ? "如何开启 Windows 远程桌面？" : (model.useVNC ? "如何在对方 Mac 上开启屏幕共享？" : "自动调节画质  ·  最高 4K"))
          Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium))
        }.font(.system(size: 12)).foregroundStyle(.secondary)
      }.buttonStyle(.plain)
    }
  }

  private var tabs: some View {
    HStack(spacing: 20) {
      ForEach(model.useRDP ? [false] : [false, true], id: \.self) { nearby in
        Button {
          network = nearby
        } label: {
          Text(nearby ? "附近设备" : "最近连接")
            .font(.system(size: 14, weight: network == nearby ? .semibold : .regular))
            .foregroundStyle(network == nearby ? Color.primary : .secondary)
            .frame(height: 34)
            .overlay(alignment: .bottom) {
              if network == nearby { Capsule().fill(blue).frame(width: 20, height: 2.5) }
            }
        }
        .buttonStyle(.plain)
        .disabled(model.busy || model.viewing)
        .accessibilityAddTraits(network == nearby ? .isSelected : [])
      }
      Spacer()
      if network {
        Button {
          model.browse(true)
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.plain).help("重新查找").accessibilityLabel("重新查找").disabled(
          model.busy || model.viewing)
      } else if !model.recent.isEmpty {
        Button("清空") { confirmClear = true }.buttonStyle(.plain).foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder private var devices: some View {
    if network && model.nearby.isEmpty {
      VStack(spacing: 8) {
        Image(systemName: "wifi").font(.title2).foregroundStyle(.secondary)
        Text(model.discoveryError ? "请检查本地网络权限" : (model.useVNC ? "正在查找屏幕共享设备" : "正在查找共享中的遥窗设备"))
        Text("通过 VPN 连接时，请直接输入 IP 地址。").font(.caption).foregroundStyle(.secondary)
      }
    } else if !network && model.recent.isEmpty {
      VStack(spacing: 8) {
        Image(systemName: "clock.arrow.circlepath").font(.system(size: 22)).foregroundStyle(
          .tertiary)
        Text("还没有连接记录").foregroundStyle(.secondary)
        Button(model.useRDP ? "如何连接 Windows 电脑？" : "如何连接另一台 Mac？") { guide = true }.buttonStyle(
          .link
        ).font(.system(size: 12))
      }
    } else {
      ScrollView {
        VStack(spacing: 2) {
          if network {
            ForEach(model.nearby, id: \.self) { service in
              Device(name: service.name, detail: nil) { model.resolve(service) }
            }
          } else {
            ForEach(model.recent) { item in
              Device(
                name: item.name ?? item.id, detail: item.name == nil ? nil : item.id,
                rdp: item.id.hasPrefix("rdp://")
              ) {
                model.reconnect(item)
              }
              .contextMenu {
                Button("复制地址") {
                  NSPasteboard.general.clearContents()
                  NSPasteboard.general.setString(item.id, forType: .string)
                }
                Button("移除记录", role: .destructive) { model.remove(item) }
              }
            }
          }
        }
      }.disabled(model.busy || model.viewing)
    }
  }
}

struct Device: View {
  let name: String
  let detail: String?
  var rdp: Bool = false
  let action: () -> Void
  @State private var hover = false
  var body: some View {
    Button(action: action) {
      HStack(spacing: 12) {
        Image(systemName: "display").font(.system(size: 18)).foregroundStyle(blue)
        VStack(alignment: .leading, spacing: 2) {
          Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
          if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
        Spacer()
        if rdp { Text("RDP").font(.caption.bold()).foregroundStyle(blue) }
        Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
      }
      .padding(.horizontal, 10)
      .frame(height: 54)
      .background(Color.primary.opacity(hover ? 0.06 : 0), in: .rect(cornerRadius: 8))
      .contentShape(.rect)
    }.buttonStyle(.plain).onHover { hover = $0 }.help("连接到 " + name)
  }
}
