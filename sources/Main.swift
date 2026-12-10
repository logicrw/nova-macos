//
//  Main.swift
//  Squirrel
//
//  Created by Leo Liu on 5/10/24.
//

import Foundation
import InputMethodKit

@main
struct SquirrelApp {
  // 自动测试用单独的用户目录：`defaults write im.nova.inputmethod.NovaSquirrel NovaUserDir <目录>`，
  // 重启 Nova 后生效；测完要 `defaults delete`，否则平时打的字也记到测试目录。见 .scratch/uitest。
  static let userDir = if let dir = UserDefaults.standard.string(forKey: "NovaUserDir"), !dir.isEmpty {
    URL(fileURLWithPath: dir, isDirectory: true)
  } else if let pwuid = getpwuid(getuid()) {
    URL(fileURLWithFileSystemRepresentation: pwuid.pointee.pw_dir, isDirectory: true, relativeTo: nil).appending(components: "Library", "NovaSquirrel")
  } else {
    try! FileManager.default.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: false).appendingPathComponent("NovaSquirrel", isDirectory: true)
  }
  // 装在 /Library/Input Methods/NovaSquirrel.app，和官方版的 Squirrel.app 并存。
  static let appDir = Bundle.main.bundleURL
  static let logDir = FileManager.default.temporaryDirectory.appending(component: "rime.nova-squirrel", directoryHint: .isDirectory)

  // swiftlint:disable:next cyclomatic_complexity
  static func main() {
    let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee

    let handled = autoreleasepool {
      let installer = SquirrelInstaller()
      let args = CommandLine.arguments
      if args.count > 1 {
        switch args[1] {
        case "--quit":
          let bundleId = Bundle.main.bundleIdentifier!
          let runningSquirrels = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
          runningSquirrels.forEach { $0.terminate() }
          // 系统按输入法拉起的进程不在 LaunchServices 的应用列表里，上面通常找不到它。
          // 再发一条通知，让正在运行的 Nova 自己退出（会先保存用户词库）。
          DistributedNotificationCenter.default().postNotificationName(.init("NovaSquirrelQuitNotification"), object: nil,
                                                                       userInfo: nil, deliverImmediately: true)
          return true
#if DEBUG
        case "--tree-preview":
          // 开发用：把一段 nova_tree 画成 PNG，不经过输入法。工程没定义 DEBUG，构建时要加
          // SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG；否则这个参数会把程序当输入法启动。
          _ = NSApplication.shared
          let panel = NovaPanel()
          let environment = ProcessInfo.processInfo.environment
          // 屏幕中间的光标，默认往下长。
          panel.position = NSRect(x: 200, y: 500, width: 1, height: 20)
          panel.prepareForPreview(upward: environment["NOVA_PREVIEW_UP"] != nil, showShare: environment["NOVA_PREVIEW_SHARE"] != nil)
          var content = NovaContent()
          content.blocks = NovaBlock.parse(tree: args[2].replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t"))
          content.preedit = args[3]
          content.candidates = args[2].isEmpty ? args[3].map { NovaCandidate(label: "1", text: String($0), comment: "") } : [NovaCandidate(label: "", text: "x", comment: "")]
          if !args[2].isEmpty { content.preedit = "" }
          // 原始字母行：NOVA_PREVIEW_LETTERS=字母，NOVA_PREVIEW_CURSOR=光标位置。
          content.letters = environment["NOVA_PREVIEW_LETTERS"] ?? ""
          content.cursor = Int(environment["NOVA_PREVIEW_CURSOR"] ?? "") ?? content.letters.count
          // 音节空隙：NOVA_PREVIEW_BREAKS=2,4（第几个字母之前）。
          content.letterBreaks = (environment["NOVA_PREVIEW_BREAKS"] ?? "").split(separator: ",").compactMap { Int($0) }
          panel.update(content)
          if let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[4]))
          }
          panel.hide()
          return true
        case "--settings-preview":
          // 开发用：把设置窗口的一页（连同标题栏和页签工具栏）或双拼键位图画成 PNG。只读设置，不写 UserDefaults、不碰 Rime。
          // 用法：Squirrel --settings-preview <layout|options|appearance|plugins|help|advanced|about|keymap|editor> <out.png> [light|dark]
          //       [-NovaUserDir 目录 -NovaLayout flypy …]
          // 后面的 -键 值 进 NSArgumentDomain，只盖住读到的值，不会写进真正的设置。
          // 环境变量 NOVA_PREVIEW_TIMING=1 时另外打印每一页切过去的用时（毫秒）。
          // 以前的版本画「选项」页时强转 NSApp.squirrelAppDelegate（这里没有 app delegate），进程直接崩掉；
          // 别的页没复现出卡住，之前看到的「卡住」多半就是这个。现在不碰 app delegate，画完直接 exit，
          // 另有 20 秒的看门狗，不会留下挂着的进程。
          DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
            FileHandle.standardError.write(Data("settings-preview: 20 秒没画完，退出\n".utf8))
            exit(2)
          }
          _ = NSApplication.shared
          NSApp.setActivationPolicy(.accessory)
          NSApp.appearance = NSAppearance(named: args.count > 4 && args[4] == "dark" ? .darkAqua : .aqua)
          func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
          let window: NSWindow
          if args[2] == "keymap" {
            window = NovaKeymapWindow.shared.prepare()
          } else if args[2] == "plugins" {
            NovaPluginsLauncher.open()
            exit(0)
          } else if args[2] == "editor" {
            // 主题编辑器，编辑「跟随系统」下当前深浅色用的那个主题（只在内存里，不存）。
            let id = NovaThemes.selection == NovaThemes.auto ? (NovaThemes.systemDark ? NovaThemes.darkID : NovaThemes.lightID) : NovaThemes.selection
            window = NovaThemeEditorWindow.prepare(theme: NovaThemes.theme(id: id).copy(), id: id)
          } else {
            let tabs: [String: NovaSettingsWindow.Tab] = ["layout": .layout, "options": .options, "appearance": .appearance,
                                                          "help": .help, "advanced": .advanced, "about": .about]
            window = NovaSettingsWindow.shared.prepare(tab: tabs[args[2]] ?? .layout)
          }
          // NOVA_PREVIEW_STATE=1：只在内存里摆出「换辅助码编译中」，看这块的样子（不写文件、不编译）。
          if ProcessInfo.processInfo.environment["NOVA_PREVIEW_STATE"] != nil {
            let builder = NovaAuxBuilder.shared
            builder.running = true
            builder.stage = 2
            builder.fraction = 0.42
            builder.elapsed = 6
            spin(0.1)
          }
          // 窗口要在屏幕上（工具栏才排版），设成全透明，不会在屏幕上闪一下。
          window.alphaValue = 0
          window.orderFrontRegardless()
          spin(0.3)
          if ProcessInfo.processInfo.environment["NOVA_PREVIEW_TIMING"] != nil {
            print("窗口 \(window.frame)，屏幕可用 \(window.screen?.visibleFrame ?? .zero)")
          }
          if ProcessInfo.processInfo.environment["NOVA_PREVIEW_TIMING"] != nil && !["keymap", "editor", "plugins"].contains(args[2]) {
            let target = NovaSettingsWindow.shared.selectedTab
            for round in ["第一轮", "第二轮"] {
              var line = [String]()
              for tab in NovaSettingsWindow.Tab.allCases + [target] {
                // 切页本身 / 排版 / 画出来，分开计时。
                let start = CACurrentMediaTime()
                NovaSettingsWindow.shared.select(tab)
                let selected = CACurrentMediaTime()
                window.contentView?.layoutSubtreeIfNeeded()
                let laidOut = CACurrentMediaTime()
                window.displayIfNeeded()
                let end = CACurrentMediaTime()
                line.append(String(format: "%d:%.1f/%.1f/%.1f", tab.rawValue, (selected - start) * 1000, (laidOut - selected) * 1000,
                                   (end - laidOut) * 1000))
                spin(0.3)
              }
              print("切页用时（毫秒）\(round)：" + line.joined(separator: " ") + String(format: "　窗口高 %.0f", window.frame.height))
            }
          }
          spin(0.3)
          if let frame = window.contentView?.superview, let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
            frame.cacheDisplay(in: frame.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[3]))
          }
          exit(0)
#endif
        case "--reload":
          DistributedNotificationCenter.default().postNotificationName(.init("NovaSquirrelReloadNotification"), object: nil)
          return true
        case "--register-input-source", "--install":
          installer.register()
          return true
        case "--finish-install":
          installer.finishInstall()
          return true
        case "--login-setup":
          installer.loginSetup()
          return true
        case "--ask-restart":
          SquirrelInstaller.askRestart(log: SquirrelInstaller.installLog)
          return true
        case "--enable-input-source":
          if args.count > 2 {
            let modes = args[2...].map { SquirrelInstaller.InputMode(rawValue: $0) }.compactMap { $0 }
            if !modes.isEmpty {
              installer.enable(modes: modes)
              return true
            }
          }
          installer.enable()
          return true
        case "--disable-input-source":
          if args.count > 2 {
            let modes = args[2...].map { SquirrelInstaller.InputMode(rawValue: $0) }.compactMap { $0 }
            if !modes.isEmpty {
              installer.disable(modes: modes)
              return true
            }
          }
          installer.disable()
          return true
        case "--select-input-source":
          if args.count > 2, let mode = SquirrelInstaller.InputMode(rawValue: args[2]) {
            installer.select(mode: mode)
          } else {
            installer.select()
          }
          return true
        case "--build":
          // Notification
          SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_update", comment: ""))
          // Build all schemas in current directory
          var builderTraits = RimeTraits.rimeStructInit()
          builderTraits.setCString("rime.squirrel-builder", to: \.app_name)
          rimeAPI.setup(&builderTraits)
          rimeAPI.deployer_initialize(nil)
          _ = rimeAPI.deploy()
          return true
        case "--export-logs":
          // 和设置 → 高级 →「导出日志」一样；可以给一个目录，默认放桌面。
          _ = NSApplication.shared
          do {
            let result = try NovaLogExport.export(to: args.count > 2 ? URL(fileURLWithPath: args[2], isDirectory: true) : nil)
            print(result.zip.path)
            result.files.forEach { print("  " + $0) }
          } catch {
            print(error.localizedDescription)
          }
          return true
        case "--sync":
          DistributedNotificationCenter.default().postNotificationName(.init("NovaSquirrelSyncNotification"), object: nil)
          return true
        case "--help":
          print(helpDoc)
          return true
        default:
          break
        }
      }
      return false
    }
    if handled {
      return
    }

    autoreleasepool {
      // find the bundle identifier and then initialize the input method server
      let main = Bundle.main
      let connectionName = main.object(forInfoDictionaryKey: "InputMethodConnectionName") as! String
      _ = IMKServer(name: connectionName, bundleIdentifier: main.bundleIdentifier!)
      // load the bundle explicitly because in this case the input method is a
      // background only application
      let app = NSApplication.shared
      let delegate = SquirrelApplicationDelegate()
      app.delegate = delegate
      app.setActivationPolicy(.accessory)

      // opencc will be configured with relative dictionary paths
      FileManager.default.changeCurrentDirectoryPath(main.sharedSupportPath!)

      if NSApp.squirrelAppDelegate.problematicLaunchDetected() {
        print("Problematic launch detected!")
        let args = ["Problematic launch detected! Squirrel may be suffering a crash due to improper configuration. Revert previous modifications to see if the problem recurs."]
        let task = Process()
        task.executableURL = "/usr/bin/say".withCString { dir in
          URL(fileURLWithFileSystemRepresentation: dir, isDirectory: false, relativeTo: nil)
        }
        task.arguments = args
        try? task.run()
      } else {
        // 内置方案改成插件之前的选择换成插件 id（只做一次），要在读辅助码、设选项之前。
        NovaPluginMigration.run()
        NSApp.squirrelAppDelegate.setupRime()
        NSApp.squirrelAppDelegate.startRime(fullCheck: false)
        NSApp.squirrelAppDelegate.loadSettings()
        // 用的不是自然码辅助码，而 app 升级后词条变了：按新词条重新生成词库，编好后自动重新加载。
        if NovaPluginStore.shared.plugin(NovaAux.scheme, type: "aux") == nil {
          DispatchQueue.main.async { NovaAux.ensureAvailable() }
        } else if NovaAux.needsRebuild {
          DispatchQueue.main.async { NovaAuxBuilder.shared.switchTo(NovaAux.scheme) }
        }
        print("Squirrel reporting!")
      }

      // finally run everything
      app.run()
      print("Squirrel is quitting...")
      rimeAPI.finalize()
    }
    return
  }

  static let helpDoc = """
Supported arguments:
Perform actions:
  --quit                     quit all Squirrel process
  --reload                   deploy
  --sync                     sync user data
  --export-logs [dir]        zip recent logs and diagnostics (default: Desktop)
  --build                    build all schemas in current directory
Install Squirrel:
  --install, --register-input-source    register input source
  --enable-input-source [source id...]  input source list optional
  --disable-input-source [source id...] input source list optional
  --select-input-source [source id]     input source optional
  --finish-install                      re-register after the installer exits (run by postinstall)
  --login-setup                         enable and select Nova at first login after install
  --ask-restart                         ask to restart now or later (opened by --finish-install)
"""
}
