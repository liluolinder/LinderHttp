/*
 * 这个库的日志：一个属于它自己的 logger，**默认什么都不做**。
 *
 * 单独一个文件，理由和 `selineDownload` 的 `download_log.cj` 一样：这是整个库里**唯一**决定
 * 「日志往哪写、写不写」的地方。原先它散落在 `client.cj` 的 `buildTransportClient` 里，那个函数是
 * 建传输客户端的，日志跟它没关系，而且落点被写死成标准输出：
 *
 *     let transportLogger = SimpleLogger(getStdOut())
 *     transportLogger.level = config.transportLogLevel
 *
 * 两个问题：
 * 1. **落点写死**。宿主把标准输出重定向到文件，框架日志就混进了它的日志；而宿主想写文件也没门路。
 * 2. 没有落点也被写死成"标准输出"这件事，让"默认关闭"变成一个需要解释的约定（级别默认 OFF 是好的，
 *    但落点不该由库来选）。
 *
 * 现在：默认落点是空流（丢弃），想记日志就把 [HttpLogger.sink] 指到文件或控制台，再打开
 * [HttpLogger.level]。
 *
 * ```cangjie
 * let log = File(Path("http.log"), OpenMode.Append)
 * HttpLogger.sink = log
 * HttpLogger.level = LogLevel.INFO
 * ```
 *
 * **流由宿主持有**：库不关它、也不替它缓冲 —— 库不该决定宿主的文件生命周期。
 */
package linderHttp.http

import std.io.OutputStream
import std.time.*
import stdx.log.*

/**
 * 什么都不写的输出流，作为本库日志的默认落点。
 *
 * 标准库没有现成的空流实现，所以自己写一个：它只有"把字节丢掉"这一个语义，正是"默认不记"需要的
 * 东西，也免得为了一个开关去引一个文件或控制台句柄。
 */
class NullOutputStream <: OutputStream {
    init() {}

    public func write(buffer: Array<Byte>): Unit {
        /* 丢掉。 */
        let _ = buffer
    }

    public func flush(): Unit {
        ()
    }
}

/**
 * 本库日志的收口。
 *
 * 做成一个全静态的类而不是几个模块级函数：库的其它部分都是 class 形态（`HttpClient` /
 * `HttpClientBuilder` / `HttpRequest`），日志没有理由例外；而且"默认不写"这件事现在有一个**名字**
 * 可以指向。
 *
 * 不收实例（`private init`）：这里没有状态可言，只有"一个落点、一个级别"。
 */
public class HttpLogger {

    /** 日志的落点。默认空流（丢弃）。 */
    private static var currentSink: OutputStream = NullOutputStream()

    /** 级别过滤。默认 OFF。 */
    private static var currentLevel: LogLevel = LogLevel.OFF

    /** 显示哪些段。默认全显示。 */
    private static var currentFields: UInt8 = 15

    private init() {}

    /**
     * 显示哪些段，按位或组合 [LogField] 的常量；默认 [LogField.ALL]。
     *
     * 段与段之间没有位置依赖：关掉中间的 `MODULE` 后，剩下几段会直接相邻，
     * 例如 `TIME | LEVEL` 输出 `[时间][INFO] 消息`。
     *
     * 典型用法：接 hilog 时时间戳由系统给，就关掉 `TIME`。
     */
    public static mut prop fields: UInt8 {
        get() {
            currentFields
        }
        set(value) {
            currentFields = value
        }
    }

    /**
     * 日志写到哪。给一个 `OutputStream` 即可。
     *
     * **所有权归调用方**：库不关它、也不替它缓冲。
     *
     * 写文件 —— 追加，不覆盖历史：
     *
     * ```cangjie
     * import std.fs.{File, OpenMode, Path, exists, Directory}
     *
     * let directory = Path("logs")
     * let path = directory.join("http.log")
     * if (!exists(directory)) {
     *     Directory.create(directory, recursive: true)   // 目录要先建，File 不会替你建
     * }
     * let file = File(path, OpenMode.Append)             // Write 会清掉旧内容，排查场景一般用 Append
     * HttpLogger.sink = file
     * HttpLogger.level = LogLevel.INFO
     * ```
     *
     * 写控制台：
     *
     * ```cangjie
     * import std.env.{getStdErr, getStdOut}
     *
     * HttpLogger.sink = getStdErr()   // 诊断信息，别混进程序自己的标准输出
     * HttpLogger.sink = getStdOut()   // 确实要跟正常输出排在一起时才用这个
     * HttpLogger.level = LogLevel.INFO
     * ```
     */
    public static mut prop sink: OutputStream {
        get() {
            currentSink
        }
        set(value) {
            currentSink = value
        }
    }

    /**
     * 日志级别：读就是当前级别，写就是开关。默认已关。
     *
     * 落点没换过时，只打开级别也什么都不写（默认落点是空流）—— 两件事都要给是刻意的：
     * 「级别」管啰不啰嗦，「落点」管往哪里去。混成一个开关，会让"我就想看看"变成往宿主的输出里灌。
     *
     * 注意：这里设的是**默认值**。单个客户端自己的 `ClientConfig.transportLogLevel` 仍然优先 ——
     * 那是一个客户端的显式选择，见 `ClientConfig.transportLogger()`。
     */
    public static mut prop level: LogLevel {
        get() {
            currentLevel
        }
        set(value) {
            currentLevel = value
        }
    }

    /**
     * 按级别建一个接到当前落点上的 [LinderLogger]。
     *
     * 之所以不用 `stdx.logger.SimpleLogger`：它的格式是「时间戳 + 级别 + 消息」，
     * 既没有库名也没有模块维度，和项目里另一个库（`zlibraryAPI4CJ`）的日志格式
     * 对不上，排查跨库问题时没法统一 `grep`。这里统一成
     * `[时间][库名字][模块][级别] 消息`。
     */
    static func logger(level: LogLevel): Logger {
        let logger = LinderLogger("transport")
        logger.level = level
        logger
    }
}

/**
 * 日志行的组成部分，按位或组合后赋给 [HttpLogger.fields]，决定每一段显不显示。
 *
 * ```cangjie
 * HttpLogger.fields = LogField.TIME | LogField.LEVEL   // 只要时间和级别
 * HttpLogger.fields = LogField.ALL                     // 默认：全显示
 * HttpLogger.fields = LogField.NONE                    // 只剩纯消息
 * ```
 *
 * 与 `zlibraryAPI4CJ` 的 `LogField` 保持同一套位定义，两个库的日志可以共用
 * 同一份配置习惯。
 */
public class LogField {
    /** 全都不显示。 */
    public static const NONE: UInt8 = 0

    /** 时间戳（`2026-12-11 22:41:27.753`）。 */
    public static const TIME: UInt8 = 1

    /** 库名字（`linder`）。 */
    public static const LIBRARY: UInt8 = 2

    /** 模块名（`transport` / `pool` / `tls` ...）。 */
    public static const MODULE: UInt8 = 4

    /** 级别（`INFO` / `ERROR` ...）。 */
    public static const LEVEL: UInt8 = 8

    /** 全显示（默认）。 */
    public static const ALL: UInt8 = 15

    private init() {}
}

/**
 * 本库的 logger 实现：把日志渲染成 `[时间][linder][模块][级别] 消息 key="value"`
 * 写进 [HttpLogger.sink]。
 *
 * 与 `zlibraryAPI4CJ` 的 `ZlibLogger` 保持同一套格式，便于两个库的日志混在
 * 同一个文件/hilog 里时用同一条 grep 规则筛选；每一段都可以用
 * [HttpLogger.fields] 关掉（例如时间戳已由 hilog 提供时关 `TIME`）。
 */
class LinderLogger <: Logger {

    /** 库名字，固定 `linder`。 */
    private static let LIB_NAME: String = "linder"

    /** 模块名（如 `transport` / `pool` / `tls`）。 */
    private let moduleValue: String

    /** 实例级别，创建时从 `ClientConfig.transportLogLevel` 带入。 */
    private var levelValue: LogLevel = LogLevel.OFF

    init(module: String) {
        this.moduleValue = module
    }

    public mut prop level: LogLevel {
        get() {
            levelValue
        }
        set(value) {
            levelValue = value
        }
    }

    public func module(): String {
        moduleValue
    }

    /**
     * 渲染并写出。
     *
     * `Logger` 的各便捷方法（`info` / `warn` ...）最终都汇聚到这里，
     * 把格式化放在这一处，所有级别的输出格式必然一致。
     */
    public func log(record: LogRecord): Unit {
        if (levelValue == LogLevel.OFF || record.level == LogLevel.OFF ||
            record.level < levelValue) {
            return
        }
        let line = render(record)
        try {
            HttpLogger.sink.write(line.toArray())
            HttpLogger.sink.flush()
        } catch (_: Exception) {
            // 日志故障不能影响请求主流程
            ()
        }
    }

    /** 拼成 `[时间][linder][模块][级别] 消息 key="value"`，按 [HttpLogger.fields] 逐段取舍。 */
    private func render(record: LogRecord): String {
        let sb = StringBuilder()
        if (shows(LogField.TIME)) {
            sb.append("[")
            sb.append(formatTime(record.time))
            sb.append("]")
        }
        if (shows(LogField.LIBRARY)) {
            sb.append("[")
            sb.append(LIB_NAME)
            sb.append("]")
        }
        if (shows(LogField.MODULE)) {
            sb.append("[")
            sb.append(moduleValue)
            sb.append("]")
        }
        if (shows(LogField.LEVEL)) {
            sb.append("[")
            sb.append(record.level.toString())
            sb.append("]")
        }
        // 前缀段与消息之间留一个空格；前缀全关时消息直接开头，不留前导空格
        if (sb.size > 0) {
            sb.append(" ")
        }
        sb.append(record.message)
        appendAttrs(sb, record.attrs)
        sb.append("\n")
        sb.toString()
    }

    private func shows(field: UInt8): Bool {
        (HttpLogger.fields & field) != 0
    }

    /** 时间戳渲染成 `2026-12-11 22:41:27.753`（本地时间，毫秒精度）。 */
    private func formatTime(time: DateTime): String {
        let pad = { value: Int64, width: Int64 =>
            var text = value.toString()
            while (text.size < width) {
                text = "0" + text
            }
            text
        }
        let month = time.month.toInteger()
        "${pad(time.year, 4)}-${pad(month, 2)}-${pad(time.dayOfMonth, 2)} " +
            "${pad(time.hour, 2)}:${pad(time.minute, 2)}:${pad(time.second, 2)}." +
            "${pad(time.nanosecond / 1_000_000, 3)}"
    }

    private func appendAttrs(sb: StringBuilder, attrs: Array<Attr>): Unit {
        for ((key, value) in attrs) {
            let writer = TextLogWriter()
            value.writeTo(writer)
            sb.append(" ${key}=\"${writer}\"")
        }
    }

    public func withAttrs(attrs: Array<Attr>): Logger {
        let derived = LinderLogger(moduleValue)
        derived.levelValue = levelValue
        derived
    }

    public func isClosed(): Bool {
        false
    }

    public func close(): Unit {}
}

/**
 * 把 `LogValue` 渲染成文本的 writer。
 *
 * `LogValue` 不实现 `ToString`，只能通过 `LogWriter` 的 `writeXxx` 系列方法
 * 序列化，所以得有一个把字节收集起来的实现。
 */
class TextLogWriter <: LogWriter & ToString {
    private let sb = StringBuilder()

    init() {}

    public func writeBool(v: Bool): Unit {
        sb.append(v)
    }

    public func writeInt(v: Int64): Unit {
        sb.append(v)
    }

    public func writeFloat(v: Float64): Unit {
        sb.append(v)
    }

    public func writeString(v: String): Unit {
        sb.append(v)
    }

    public func writeNone(): Unit {
        sb.append("none")
    }

    public func writeDateTime(v: DateTime): Unit {
        sb.append(v.toString())
    }

    public func writeDuration(v: Duration): Unit {
        sb.append(v.toString())
    }

    public func writeException(v: Exception): Unit {
        sb.append(v.message)
    }

    public func writeKey(v: String): Unit {
        sb.append(v)
    }

    public func writeValue(v: LogValue): Unit {
        v.writeTo(this)
    }

    public func startArray(): Unit {
        sb.append("[")
    }

    public func endArray(): Unit {
        sb.append("]")
    }

    public func startObject(): Unit {
        sb.append("{")
    }

    public func endObject(): Unit {
        sb.append("}")
    }

    public func writeSeparator(): Unit {
        sb.append(" ")
    }

    public func writeTypeName(name: String): Unit {
        sb.append(name)
    }

    public func toString(): String {
        sb.toString()
    }
}
