/*
 * 系统静态代理读取（运行时跨平台）。
 *
 * LinderHttp 的传输层不经过系统网络栈，所以看不到 Windows/macOS/Linux 的
 * “系统代理”。本文件在 build 时兜底读取：
 *   - Windows：注册表 Internet Settings 的 ProxyEnable + ProxyServer；
 *   - macOS：`scutil --proxy`；
 *   - Linux：GNOME `gsettings` 的 manual 代理。
 *
 * 说明：cjpm 的 source-set 实验特性要求一个 source-set 只含一个包，而 LinderHttp
 * 是 linderHttp + linderHttp.http 的多包结构；把平台实现拆进 source-set 会触发
 * “Multiplatform package contains different package headers”。因此这里用
 * **公共包 + 运行时探测**：不依赖 @When，也不破坏 LinderHttp 的多包结构。
 * 命令不存在/执行失败一律返回空，不影响直连。
 */
package linderHttp.http

import std.env.getVariable
import std.process.executeWithOutput

/** 系统静态代理；空串表示该协议不使用代理。 */
public class SystemProxySetting {
    public let http: String
    public let https: String

    public init(http: String, https: String) {
        this.http = http
        this.https = https
    }

    public func isEmpty(): Bool {
        http.isEmpty() && https.isEmpty()
    }
}

/** 生效的系统代理：环境变量优先（LinderHttp 原本就会读），否则读系统静态代理。 */
public func effectiveSystemProxy(): SystemProxySetting {
    if (environmentProxyConfigured()) {
        return SystemProxySetting("", "")
    }
    platformSystemProxy()
}

/** 环境变量里是否已经配了代理（LinderHttp 默认会读这些变量）。 */
private func environmentProxyConfigured(): Bool {
    for (name in ["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy",
        "ALL_PROXY", "all_proxy"]) {
        match (getVariable(name)) {
            case Some(value) =>
                if (!value.trimAscii().isEmpty()) {
                    return true
                }
            case None => ()
        }
    }
    false
}

/** 当前系统名（Windows 的 `OS=Windows_NT`；macOS/Linux 通常为空）。 */
private func runningOnWindows(): Bool {
    match (getVariable("OS")) {
        case Some(value) => value.toAsciiLower().contains("windows")
        case None => false
    }
}

/** 代理地址补 scheme：系统里通常只写 host:port。 */
private func normalizeProxyUrl(value: String): String {
    let trimmed = value.trimAscii().replace("'", "")
    if (trimmed.isEmpty()) {
        return ""
    }
    if (trimmed.contains("://")) {
        return trimmed
    }
    "http://" + trimmed
}

/** host + port 拼代理地址；port 为空/0 时只用 host。 */
private func hostPortProxy(host: String, port: String): String {
    let hostValue = host.trimAscii().replace("'", "")
    let portValue = port.trimAscii().replace("'", "")
    if (hostValue.isEmpty()) {
        return ""
    }
    if (portValue.isEmpty() || portValue == "0") {
        return normalizeProxyUrl(hostValue)
    }
    normalizeProxyUrl(hostValue + ":" + portValue)
}

/** 只有一边有代理时复用另一边（http 代理也能 CONNECT https）。 */
private func completeProxyPair(http: String, https: String): SystemProxySetting {
    var httpValue = http
    var httpsValue = https
    if (httpValue.isEmpty()) {
        httpValue = httpsValue
    }
    if (httpsValue.isEmpty()) {
        httpsValue = httpValue
    }
    SystemProxySetting(httpValue, httpsValue)
}

/* -------------------------------------------------- 各平台探测 */

private func platformSystemProxy(): SystemProxySetting {
    if (runningOnWindows()) {
        return windowsSystemProxy()
    }
    // macOS：scutil 存在且成功时直接使用；Linux 上没有这个命令，抛异常后继续 gsettings。
    let darwin = runProxyCommand("/usr/sbin/scutil", ["--proxy"], parseScutilProxy)
    if (!darwin.isEmpty()) {
        return darwin
    }
    linuxSystemProxy()
}

/** 执行命令并解析输出；失败返回空设置。 */
private func runProxyCommand(command: String, args: Array<String>,
    parser: (String) -> SystemProxySetting): SystemProxySetting {
    try {
        let (code, stdout, _) = executeWithOutput(command, args)
        if (code != 0) {
            return SystemProxySetting("", "")
        }
        parser(String.fromUtf8(stdout))
    } catch (_: Exception) {
        SystemProxySetting("", "")
    }
}

private let INTERNET_SETTINGS_KEY: String =
    "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings"

private func windowsSystemProxy(): SystemProxySetting {
    runProxyCommand("reg.exe", ["query", INTERNET_SETTINGS_KEY], parseSystemProxyRegistry)
}

private func linuxSystemProxy(): SystemProxySetting {
    let mode = gsettingsValue(["get", "org.gnome.system.proxy", "mode"])
    if (mode.trimAscii().replace("'", "").toAsciiLower() != "manual") {
        return SystemProxySetting("", "")
    }
    let httpHost = gsettingsValue(["get", "org.gnome.system.proxy.http", "host"])
    let httpPort = gsettingsValue(["get", "org.gnome.system.proxy.http", "port"])
    let httpsHost = gsettingsValue(["get", "org.gnome.system.proxy.https", "host"])
    let httpsPort = gsettingsValue(["get", "org.gnome.system.proxy.https", "port"])
    let same = gsettingsValue(["get", "org.gnome.system.proxy", "use-same-proxy"])
        .trimAscii() == "true"
    parseGnomeProxy(mode, httpHost, httpPort, httpsHost, httpsPort, same)
}

private func gsettingsValue(args: Array<String>): String {
    try {
        let (code, stdout, _) = executeWithOutput("gsettings", args)
        if (code != 0) {
            return ""
        }
        String.fromUtf8(stdout).trimAscii()
    } catch (_: Exception) {
        ""
    }
}

/* -------------------------------------------------- 纯解析（可单测） */

/** 从 `reg query` 输出里取一个值（同一行最后一个空白分隔的 token）。 */
private func registryValue(output: String, name: String): String {
    for (line in output.split("\n")) {
        let parts = line.trimAscii().split(" ", removeEmpty: true)
        if (parts.size >= 2 && parts[0] == name) {
            return parts[parts.size - 1]
        }
    }
    return ""
}

/** 解析 Windows `reg query ... Internet Settings` 的输出。 */
public func parseSystemProxyRegistry(output: String): SystemProxySetting {
    let enable = registryValue(output, "ProxyEnable")
    // reg.exe 对 DWORD 输出 0x1；不同区域/版本也可能是 1
    if (enable != "0x1" && enable != "1") {
        return SystemProxySetting("", "")
    }
    let server = registryValue(output, "ProxyServer")
    if (server.isEmpty()) {
        // 只有 AutoConfigURL（PAC）时没法静态解析
        return SystemProxySetting("", "")
    }
    var http = ""
    var https = ""
    var sawKey = false
    for (entry in server.split(";", removeEmpty: true)) {
        let pair = entry.split("=", 2)
        if (pair.size < 2) {
            continue
        }
        sawKey = true
        let key = pair[0].trimAscii().toAsciiLower()
        let value = normalizeProxyUrl(pair[1])
        if (key == "http") {
            http = value
        } else if (key == "https") {
            https = value
        }
    }
    if (!sawKey) {
        let single = normalizeProxyUrl(server)
        return SystemProxySetting(single, single)
    }
    completeProxyPair(http, https)
}

/** 从 `scutil --proxy` 输出里取一个 key 的值。 */
private func scutilValue(output: String, name: String): String {
    for (line in output.split("\n")) {
        let parts = line.trimAscii().split(":", 2)
        if (parts.size == 2 && parts[0].trimAscii() == name) {
            return parts[1].trimAscii()
        }
    }
    return ""
}

/** 解析 macOS `scutil --proxy` 输出。 */
public func parseScutilProxy(output: String): SystemProxySetting {
    let http = if (scutilValue(output, "HTTPEnable") == "1") {
        hostPortProxy(scutilValue(output, "HTTPProxy"), scutilValue(output, "HTTPPort"))
    } else {
        ""
    }
    let https = if (scutilValue(output, "HTTPSEnable") == "1") {
        hostPortProxy(scutilValue(output, "HTTPSProxy"), scutilValue(output, "HTTPSPort"))
    } else {
        ""
    }
    completeProxyPair(http, https)
}

/** 解析 GNOME 的 manual 代理。 */
public func parseGnomeProxy(mode: String, httpHost: String, httpPort: String,
    httpsHost: String, httpsPort: String, useSameProxy: Bool): SystemProxySetting {
    let normalizedMode = mode.trimAscii().replace("'", "").toAsciiLower()
    if (normalizedMode != "manual") {
        return SystemProxySetting("", "")
    }
    var http = hostPortProxy(httpHost, httpPort)
    var https = hostPortProxy(httpsHost, httpsPort)
    if (useSameProxy && https.isEmpty()) {
        https = http
    }
    if (http.isEmpty() && !https.isEmpty()) {
        http = https
    }
    if (https.isEmpty() && !http.isEmpty()) {
        https = http
    }
    SystemProxySetting(http, https)
}
