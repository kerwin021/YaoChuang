import SwiftUI

struct Guide: View {
  private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
  @State var mode: ConnectionMode
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 17) {
      Text("第一次连接").font(.title2.bold())
      Picker("连接方式", selection: $mode) {
        ForEach(ConnectionMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
      if mode == .rdp {
        step(1, "Windows · 开启远程桌面", "在「设置 → 系统 → 远程桌面」中启用，保留网络级别身份验证（NLA）。家庭版无法作为被控端。")
        step(2, "这台 Mac · 连接", "选「Windows RDP」，输入 IP 或电脑名称。默认端口为 3389，也可填写 主机名:端口。")
        step(3, "使用 Windows 账户登录", "输入有远程桌面权限的用户名和密码。遇到证书提示时，请先与管理员核对指纹。登录可能锁定远端本地屏幕。")
        VStack(alignment: .leading, spacing: 6) {
          Label("键盘与画面", systemImage: "keyboard").fontWeight(.semibold)
          Text("⌘ 和 Control 对应 Ctrl，Option 对应 Alt。点画面右侧悬浮按钮展开操作，可上下拖动。若画面异常，可关闭图形加速后再连接。")
        }.font(.system(size: 12)).foregroundStyle(.secondary)
          .padding(14).background(blue.opacity(0.07), in: .rect(cornerRadius: 12))
      } else if mode == .vnc {
        step(1, "对方 Mac · 打开屏幕共享", "打开「系统设置 → 通用 → 共享」，启用「屏幕共享」，点右侧信息按钮查看共享地址。")
        step(2, "设置独立的 VNC 密码", "勾选「VNC 显示程序可以使用密码控制屏幕」，设置独立密码，最多 8 位英文字符、数字或符号。不要使用 Mac 登录密码。")
        step(3, "在遥窗中连接", "选择「对方免安装」，粘贴 vnc:// 地址或输入 IP，点连接并填写 VNC 密码。用完可在对方 Mac 上关闭 VNC 访问。")
        VStack(alignment: .leading, spacing: 6) {
          Label("连接前确认网络", systemImage: "lock.open").fontWeight(.semibold)
          Text("标准 VNC 不加密画面或按键。建议使用加密 VPN，切勿直接暴露到公网。分辨率和刷新速度由远端及网络决定。")
        }.font(.system(size: 12)).foregroundStyle(.secondary)
          .padding(14).background(blue.opacity(0.07), in: .rect(cornerRadius: 12))
      } else {
        step(
          1, "另一台 Mac · 共享",
          "两端都打开新版遥窗。在另一台 Mac 点「共享」，授权录屏并生成邀请。如需键鼠控制，还需授权辅助功能。")
        step(
          2, "这台 Mac · 连接",
          "从附近设备选择，或输入 IP，再填 4 位邀请码。也可以粘贴完整邀请。使用 VPN 时请选择能互通的地址。")
        step(
          3, "确认后打开桌面",
          "在共享端同意观看，或勾选允许控制。画面在遥窗中打开，点击右侧悬浮按钮可全屏、调整画质或断开。")
        VStack(alignment: .leading, spacing: 6) {
          Label("画质与延迟", systemImage: "display").fontWeight(.semibold)
          Text("自动模式按网络往返时间调整码率。清晰优先保留更多细节，流畅优先限制到 1080p / 30 fps。分辨率受主屏幕限制。")
        }
        .font(.system(size: 12)).foregroundStyle(.secondary)
        .padding(14).background(blue.opacity(0.07), in: .rect(cornerRadius: 12))
      }
      HStack {
        Text("遥窗 " + version + "  ·  " + mode.rawValue).font(.caption).foregroundStyle(
          .secondary)
        Spacer()
        Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }.frame(width: 380).padding(28).fixedSize(horizontal: false, vertical: true)
  }

  private func step(_ n: Int, _ title: String, _ body: String) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Text(String(n)).font(.system(size: 13, weight: .semibold)).foregroundStyle(blue)
        .frame(width: 24, height: 24).background(blue.opacity(0.10), in: Circle())
      VStack(alignment: .leading, spacing: 6) {
        Text(title).font(.system(size: 15, weight: .semibold))
        Text(body).foregroundStyle(.secondary).lineSpacing(3).fixedSize(
          horizontal: false, vertical: true)
      }
    }
  }
}
