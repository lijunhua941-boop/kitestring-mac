import Foundation

/// The command line's own wording in Chinese, English and Spanish (HostLanguage.current: VIBETERM_LANG,
/// else LC_ALL, LC_MESSAGES, LANG; unset is English). Chinese is the text the helper printed before it
/// spoke other languages, byte for byte. Errors keep going through `cliErrorText`; JSON, `list` rows,
/// `version`, `inbox`, `uninstall-check` and fingerprints are not words and stay as they are.
enum CLIText {
    static func usage(_ language: HostLanguage = .current) -> String {
        language.pick(usageZH, usageEN, usageES)
    }

    static let usageZH = """
    用法：vibeterm <命令>
      pair [--copy]                配对 iPhone（显示二维码；--copy 同时复制配对链接，配对结束后清除）
      start | stop-server          启动 / 停止会话服务（请在 Mac 本机终端运行 start）
      claude | codex | shell [--cwd 目录] [--title 标题] [--detach] [-- 传给工具的参数]
                                   新建会话并连接（--detach 只创建；shell 是普通登录 shell）
      login claude | codex          在受管会话里运行该工具的登录命令（手机上也能完成）
      list                         列出会话
      attach <编号>                连接会话      show [编号]  在新终端窗口打开会话
      rename <编号> <标题>         重命名        close <编号>  结束会话
      doctor                       环境诊断      fingerprint   显示本机 SSH 指纹
      inbox                        在访达中打开手机发来的文件
      files [allow|revoke 目录]     手机可浏览的额外目录（默认只有各会话自己的工作目录）
      dictation [show|use 网址|local [端口]|off]  手机语音输入由哪台 Mac 识别（默认关闭，手机自己识别；local 用本机听写服务，use 用另一台的 Tailscale 入口）
      feedback [list|show 编号|path]  手机发到这台 Mac 的反馈（含所附诊断记录）
      push [status|test|off]       锁屏提醒：哪些手机登记了、发一条测试提醒、全部关闭
      brief [status|on|off]        会话摘要：AI 摘要是否开启、今天用了几次；开 / 关
      usage [status|on|off|refresh|history]  额度监控：状态、开 / 关、立即读取、历史（自动重置在手机上打开）
      authorize '<公钥>' [--label L] | deauthorize --label L|--all|--key SHA256:…
      machines                     各台 Mac 的标签，标出这一台；--json 给脚本用
      devices                      已配对的设备（名称、配对时间、指纹）；deauthorize --key 撤销其中一台
      status                       安装状态（JSON）；install / uninstall 见 scripts/install.sh、Kitestring for Mac
      repair | version | help
    """

    static let usageEN = """
    Usage: vibeterm <command>
      pair [--copy]                Pair an iPhone (shows a QR code; --copy also copies the pairing link and clears it when pairing ends)
      start | stop-server          Start / stop the session service (run start in a terminal on this Mac)
      claude | codex | shell [--cwd DIR] [--title TITLE] [--detach] [-- ARGUMENTS FOR THE TOOL]
                                   Create a session and attach to it (--detach only creates it; shell is a plain login shell)
      login claude | codex         Run the tool’s login command in a managed session (it can be finished on the phone too)
      list                         List the sessions
      attach <number>              Attach to a session      show [number]   Open a session in a new Terminal window
      rename <number> <title>      Rename a session         close <number>  End a session
      doctor                       Check this Mac’s setup   fingerprint     Show this Mac’s SSH fingerprints
      inbox                        Open the files sent from the phone in Finder
      files [allow|revoke DIR]     Extra folders the phone can browse (by default only each session’s own working folder)
      dictation [show|use URL|local [PORT]|off]  Which Mac recognizes the phone’s voice input (off by default: the phone recognizes it itself; local uses this Mac’s dictation service, use another Mac’s Tailscale address)
      feedback [list|show ID|path] Feedback sent from the phone to this Mac (with any diagnostics attached)
      push [status|test|off]       Lock-screen alerts: which phones registered, send a test alert, turn them all off
      brief [status|on|off]        Session summaries: whether AI summaries are on and today’s count; turn them on / off
      usage [status|on|off|refresh|history]  Usage monitor: state, on / off, read now, history (automatic resets are turned on from the phone)
      authorize '<public key>' [--label L] | deauthorize --label L|--all|--key SHA256:…
      machines                     Each Mac's label, this one marked; --json for scripts
      devices                      Paired devices (name, pairing time, fingerprint); deauthorize --key revokes one of them
      status                       Install status (JSON); for install / uninstall see scripts/install.sh or Kitestring for Mac
      repair | version | help
    """

    static let usageES = """
    Uso: vibeterm <comando>
      pair [--copy]                Vincular un iPhone (muestra un código QR; --copy también copia el enlace de vinculación y lo borra al terminar)
      start | stop-server          Iniciar / detener el servicio de sesiones (ejecuta start en un terminal de este Mac)
      claude | codex | shell [--cwd CARPETA] [--title TÍTULO] [--detach] [-- ARGUMENTOS PARA LA HERRAMIENTA]
                                   Crear una sesión y conectarse a ella (--detach solo la crea; shell es un shell de inicio de sesión normal)
      login claude | codex         Ejecutar el comando de inicio de sesión de la herramienta en una sesión gestionada (también se puede terminar en el teléfono)
      list                         Listar las sesiones
      attach <número>              Conectarse a una sesión   show [número]   Abrir una sesión en una ventana nueva del Terminal
      rename <número> <título>     Renombrar una sesión      close <número>  Terminar una sesión
      doctor                       Diagnosticar este Mac     fingerprint     Mostrar las huellas SSH de este Mac
      inbox                        Abrir en el Finder los archivos enviados desde el teléfono
      files [allow|revoke CARPETA] Carpetas adicionales que el teléfono puede explorar (por defecto, solo la carpeta de trabajo de cada sesión)
      dictation [show|use URL|local [PUERTO]|off]  Qué Mac reconoce la entrada de voz del teléfono (desactivado por defecto: el teléfono la reconoce por sí mismo; local usa el servicio de dictado de este Mac, use la dirección de Tailscale de otro Mac)
      feedback [list|show ID|path] Comentarios enviados desde el teléfono a este Mac (con los diagnósticos adjuntos)
      push [status|test|off]       Avisos en la pantalla bloqueada: qué teléfonos se registraron, enviar un aviso de prueba, desactivarlos todos
      brief [status|on|off]        Resúmenes de sesión: si los resúmenes con IA están activados y cuántos van hoy; activarlos / desactivarlos
      usage [status|on|off|refresh|history]  Control de uso: estado, activar / desactivar, leer ahora, historial (los reinicios automáticos se activan en el teléfono)
      authorize '<clave pública>' [--label L] | deauthorize --label L|--all|--key SHA256:…
      machines                     Etiqueta de cada Mac, con este marcado; --json para scripts
      devices                      Dispositivos vinculados (nombre, fecha de vinculación, huella); deauthorize --key revoca uno de ellos
      status                       Estado de la instalación (JSON); para install / uninstall, consulta scripts/install.sh o Kitestring for Mac
      repair | version | help
    """

    /// `vibeterm pair`: what it prints while it checks the Mac, shows the code and waits.
    enum Pair {
        static func checking(_ l: HostLanguage) -> String {
            l.pick("VibeTerm 配对：检查 Mac 环境…", "Pairing an iPhone: checking this Mac…", "Vinculación de un iPhone: comprobando este Mac…")
        }
        static func tailscale(_ ip: String, _ l: HostLanguage) -> String {
            l.pick("  ✓ Tailscale：\(ip)", "  ✓ Tailscale: \(ip)", "  ✓ Tailscale: \(ip)")
        }
        static func remoteLoginReason(_ status: RemoteLoginStatus, _ l: HostLanguage) -> String {
            switch status {
            case .unconfirmed:
                return l.pick("无法确认系统远程登录或当前用户的访问权限。", "Could not verify Remote Login or access for this user.",
                              "No se pudo comprobar la sesión remota o el acceso de este usuario.")
            case .notAllowed:
                return l.pick("“远程登录”已开启，但“允许访问”里没有当前用户。",
                              "Remote Login is on, but the current user is not in “Allow access for”.",
                              "La Sesión remota está activada, pero el usuario actual no figura en «Permitir acceso a».")
            case .portInUse:
                return l.pick("端口 22 有程序在应答，但不是系统的“远程登录”。",
                              "Something answers on port 22, but it is not the system’s Remote Login.",
                              "Algo responde en el puerto 22, pero no es la Sesión remota del sistema.")
            default:
                return l.pick("“远程登录”未开启。", "Remote Login is off.", "La Sesión remota está desactivada.")
            }
        }
        static func openedSharing(_ reason: String, _ l: HostLanguage) -> String {
            l.pick("  ✗ \(reason)已为你打开「系统设置 › 通用 › 共享」，请打开“远程登录”并允许当前用户，这里会自动继续（最多等 3 分钟）…",
                   "  ✗ \(reason) System Settings › General › Sharing is now open: turn on Remote Login and allow the current user; this continues by itself (it waits up to 3 minutes)…",
                   "  ✗ \(reason) Se abrió Ajustes del Sistema › General › Compartir: activa la Sesión remota y permite el acceso al usuario actual; esto continuará solo (espera hasta 3 minutos)…")
        }
        static func remoteLoginOn(_ l: HostLanguage) -> String {
            l.pick("  ✓ 远程登录（SSH）已开启", "  ✓ Remote Login (SSH) is on", "  ✓ Sesión remota (SSH) activada")
        }
        static func serviceRunning(_ l: HostLanguage) -> String {
            l.pick("  ✓ 会话服务运行中", "  ✓ The session service is running", "  ✓ El servicio de sesiones está en marcha")
        }
        static func previewOpened(_ l: HostLanguage) -> String {
            l.pick("已在“预览”里打开大号二维码；下面是同一个码：",
                   "A large QR code is open in Preview; here is the same code:",
                   "Se abrió un código QR grande en Vista Previa; este es el mismo código:")
        }
        static func noQR(_ l: HostLanguage) -> String {
            l.pick("（无法生成二维码，请在手机上用“粘贴配对链接”）",
                   "(The QR code could not be made; paste the pairing link on the phone instead)",
                   "(No se pudo generar el código QR; pega el enlace de vinculación en el teléfono)")
        }
        static func scan(_ l: HostLanguage) -> String {
            l.pick("用 iPhone 相机或 VibeTerm 的“扫码配对”扫描上面的二维码（10 分钟内有效，只能用一次）。",
                   "Scan the code above with the iPhone Camera or with Scan to Pair in the app (valid for 10 minutes, single use).",
                   "Escanea el código de arriba con la Cámara del iPhone o con Escanear para vincular en la app (válido 10 minutos, de un solo uso).")
        }
        static func copied(_ l: HostLanguage) -> String {
            l.pick("配对链接也已复制到剪贴板（配对结束后自动清除）：手机 VibeTerm 里点“粘贴配对链接”同样可以。等待手机…（Ctrl-C 取消）",
                   "The pairing link is also on the clipboard (cleared when pairing ends): tapping Paste in the app on the iPhone works too. Waiting for the phone… (Ctrl-C to cancel)",
                   "El enlace de vinculación también está en el portapapeles (se borra al terminar la vinculación): también puedes tocar Pegar en la app del iPhone. Esperando al teléfono… (Ctrl-C para cancelar)")
        }
        static func copyHint(_ l: HostLanguage) -> String {
            l.pick("也可以运行 vibeterm pair --copy，把配对链接复制到剪贴板，在手机上粘贴。等待手机…（Ctrl-C 取消）",
                   "You can also run vibeterm pair --copy to copy the pairing link to the clipboard and paste it on the phone. Waiting for the phone… (Ctrl-C to cancel)",
                   "También puedes ejecutar vibeterm pair --copy para copiar el enlace de vinculación al portapapeles y pegarlo en el teléfono. Esperando al teléfono… (Ctrl-C para cancelar)")
        }
        static func canceled(_ l: HostLanguage) -> String {
            l.pick("\n已取消，配对码已作废。", "\nCanceled; the pairing code no longer works.", "\nCancelado; el código de vinculación ya no sirve.")
        }
        static func paired(_ device: String?, _ l: HostLanguage) -> String {
            l.pick("✅ 配对成功\(device.map { "：\($0)" } ?? "")。回到手机即可使用；以后换手机或重装 App 时再运行一次 vibeterm pair。",
                   "✅ Paired\(device.map { ": \($0)" } ?? ""). Go back to the phone to use it; run vibeterm pair again when you switch phones or reinstall the app.",
                   "✅ Vinculado\(device.map { ": \($0)" } ?? ""). Vuelve al teléfono para usarlo; ejecuta vibeterm pair de nuevo cuando cambies de teléfono o reinstales la app.")
        }
        static func expired(_ l: HostLanguage) -> String {
            l.pick("配对码已过期（10 分钟）。重新运行 vibeterm pair。",
                   "The pairing code has expired (10 minutes). Run vibeterm pair again.",
                   "El código de vinculación ha caducado (10 minutos). Vuelve a ejecutar vibeterm pair.")
        }
    }
}
