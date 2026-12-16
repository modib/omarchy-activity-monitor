import QtQuick
import Quickshell.Io
import "Model.js" as Model

// Samples CPU, memory, and GPU telemetry straight out of /proc and /sys.
//
// Apple thermal sampling runs asynchronously to keep sensor I/O off the UI thread.
// One instance exists per monitor, since the bar mounts a widget per screen.
// The reads are cheap enough that this is not worth coordinating.
Item {
  id: root

  property var settings: ({})

  // Set false on a screen this widget is not drawn on: the timers stop and the
  // probe never runs, so a hidden instance costs nothing.
  property bool active: true

  // Resolved from this file's own location rather than spelled out, so a fork
  // that renames the plugin id does not silently lose the helper.
  readonly property string pluginDir: {
    var dir = String(Qt.resolvedUrl("."))
    if (dir.indexOf("file://") === 0) dir = dir.substring(7)
    return dir.replace(/\/$/, "")
  }
  readonly property string probePath: pluginDir + "/hw-probe"

  readonly property int intervalSec: intSetting("refreshIntervalSec", 2, 1, 60)

  // User-supplied fan RPM source overriding the probed hwmon input when it
  // reports a nonnegative value. Set via config/panel for firmware that reports
  // a stuck 0 (HP 250 G9 / kernel bug 221149 — see README "Fan override").
  readonly property string fanOverridePath: {
    var path = String(setting("fanOverridePath", "")).trim()
    return path === "" ? "" : path
  }

  // ------------------------------------------------------------- discovery

  property var probe: Model.parseProbe("")
  property bool discoveryFinished: false
  readonly property var cpuInfo: probe.cpu
  readonly property var gpuInfo: Model.pickGpu(probe.gpus, setting("gpu", "auto"))
  readonly property bool hasGpu: gpuInfo !== null
  readonly property bool gpuIsNvidia: hasGpu && String(gpuInfo.kind) === "nvidia"

  readonly property var fanInfo: probe.fan
  readonly property bool hasFan: fanInfo !== null && fanInfo !== undefined
  // Chassis sensors do not depend on the selected graphics adapter.
  readonly property bool appleThermals: cpuInfo.appleThermals === true
  readonly property string agxCard: hasGpu && gpuInfo.agxStatsPath ? String(gpuInfo.card) : ""
  readonly property bool gpuIsAgx: agxCard !== ""
  onAgxCardChanged: {
    // A newly selected adapter may have no counterpart for a previous metric.
    gpuPercent = -1
    gpuWatts = -1
    gpuMhz = -1
    gpuTempC = -1
    gpuRpm = -1
    gpuVramUsedBytes = -1
    gpuVramTotalBytes = -1
    requestedClock = false
  }
  readonly property bool hasTempSensor: appleThermals ? cpuTempC > 0 : cpuTempFile.path !== ""
  property var appleFans: []
  property var coolingStates: []
  property bool usingFanOverride: false
  property bool requestedClock: false
  readonly property bool hasAppleFans: appleThermals && appleFans.length > 0
  readonly property bool hasFanSensor: appleThermals ? hasAppleFans || usingFanOverride
    : (fanFile.path !== "" && fanInfo.path !== undefined && fanInfo.path !== null && fanInfo.path !== "")
      || fanOverrideFile.path !== ""

  function fanText(fan) {
    function rpm(n) { return Number.isFinite(n) && n >= 0 ? String(n) : "–" }
    return rpm(fan.rpm) + " / " + rpm(fan.target) + " rpm"
  }

  readonly property string coolingText: {
    var states = coolingStates
    if (states.length === 0) return "–"
    var label = states.some(x => x > 0) ? "Limiting" : states.every(x => x === 0) ? "Inactive" : "Unknown"
    return label + "  ·  " + states.map(x => x < 0 ? "–" : x).join(" / ")
  }

  function sampleApple() {
    if (thermalProbe.running) return
    thermalProbe.card = agxCard
    thermalProbe.overridePath = fanOverridePath
    thermalProbe.command = ["/usr/bin/python3", "-I", pluginDir + "/apple-thermal.py",
                            thermalProbe.card, thermalProbe.overridePath]
    thermalProbe.running = true
  }

  function applyApple(text) {
    if (!active || !appleThermals || thermalProbe.overridePath !== fanOverridePath) return
    var data = {}
    try { data = JSON.parse(text) || {} } catch (error) {}
    appleFans = Array.isArray(data.fans) ? data.fans : []
    coolingStates = Array.isArray(data.states) ? data.states : []
    cpuTempC = Number.isFinite(data.cpu) ? data.cpu : -1
    usingFanOverride = Number.isFinite(data.override) && data.override >= 0
    fanRpm = usingFanOverride ? data.override : appleFans.reduce((peak, fan) => Math.max(peak, fan.rpm), -1)
    if (cpuTempC < 0) tempHistory = []
    if (fanRpm < 0) fanHistory = []
    pushSensorHistory(cpuTempC, fanRpm)

    // A pending sample must never overwrite another adapter's readings.
    if (!gpuIsAgx || thermalProbe.card !== agxCard) return
    var agx = Model.parseAgxStats(data.agx)
    gpuPercent = agx.percent
    gpuWatts = agx.watts
    gpuMhz = agx.mhz
    requestedClock = agx.requested
    // The firmware raw temperature fields have no portable Celsius conversion.
    gpuTempC = Number.isFinite(data.gpu) ? data.gpu : -1
  }

  // -------------------------------------------------------------- readings
  //
  // -1 means "this machine does not report it" or "not sampled yet". Every
  // formatter in Model.js renders that as a dash, so a missing sensor degrades
  // to a gap in the readout instead of a zero that looks like real data.

  property real cpuPercent: -1
  property real cpuTempC: -1
  property real cpuMhz: -1
  property var load: null

  // System fan RPM, from the EC-backed fan input hw-probe located. -1 on
  // machines whose fan is not readable, the live value otherwise.
  property real fanRpm: -1

  property var memory: null
  readonly property real memPercent: memory ? memory.percent : -1

  // Rolling history of the last 60 seconds, sampled once a second by a
  // lightweight pusher so the graphs glide instead of stepping between ticks.
  // File reads still happen on intervalSec; history just duplicates the latest
  // reading in between, so buffering costs nothing but an array push.
  // CPU entries carry the {user, system, iowait} stack; memory entries carry
  // the {apps, cache, buffers} buckets. Temperature/fan stay scalar.
  property var cpuHistory: []
  property var memHistory: []
  property var tempHistory: []
  property var fanHistory: []
  readonly property int historyCap: 60
  readonly property int historySeconds: historyCap

  property real gpuPercent: -1
  property real gpuTempC: -1
  property real gpuWatts: -1
  property real gpuRpm: -1
  property real gpuMhz: -1
  property real gpuVramUsedBytes: -1
  property real gpuVramTotalBytes: -1
  readonly property real gpuVramPercent: gpuVramTotalBytes > 0
    ? Model.clamp(100 * gpuVramUsedBytes / gpuVramTotalBytes, 0, 100) : -1

  // The process readouts behind the popup's Heaviest CPU and Heaviest Memory
  // lists. processReport is replaced wholesale by the last completed proc-probe
  // run; every consumer binds to it read-only.
  property var processReport: Model.parseProcessReport("")
  readonly property int processIntervalSec: intSetting("processProbeIntervalSec", 8, 3, 60)
  readonly property string procProbePath: pluginDir + "/proc-probe"

  // Cumulative jiffies from the previous tick. CPU usage is the ratio between
  // two samples, so there is nothing to show until the second one lands.
  property var _prevJiffies: null

  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  function intSetting(name, fallback, min, max) {
    var n = parseInt(String(setting(name, fallback)), 10)
    if (!isFinite(n)) n = fallback
    return Math.max(min, Math.min(max, n))
  }

  // hwmon reports temperatures in millidegrees, but a handful of drivers
  // report whole degrees. Anything under 200 is already in degrees.
  function readTemp(view) {
    var raw = Model.toNumber(view.text(), -1)
    if (!isFinite(raw) || raw <= 0) return -1
    return raw > 200 ? raw / 1000 : raw
  }

  function readNumber(view, divisor) {
    var raw = Model.toNumber(view.text(), -1)
    if (!isFinite(raw) || raw < 0) return -1
    return divisor ? raw / divisor : raw
  }

  function refreshProbe() {
    probeProcess.command = [probePath]
    probeProcess.running = true
  }

  function pushHistory(cpuStack, memory) {
    var cap = root.historyCap
    var c = root.cpuHistory.slice()
    if (cpuStack && isFinite(cpuStack.user) && cpuStack.user >= 0) {
      c.push({ user: cpuStack.user, system: cpuStack.system, iowait: cpuStack.iowait })
      if (c.length > cap) c.shift()
    }
    root.cpuHistory = c

    var m = root.memHistory.slice()
    if (memory && isFinite(memory.usedPct) && memory.usedPct >= 0) {
      m.push({ apps: memory.usedPct, cache: memory.cachePct, buffer: memory.bufferPct })
      if (m.length > cap) m.shift()
    }
    root.memHistory = m
  }

  // Like the load history, but for the sensor pair: temperature normalized onto
  // the 20-90 °C scale and fan speed onto a 0-6000 rpm scale, so both draw in
  // the same 0-100 slot as the load graphs.
  function pushSensorHistory(tempC, fanRpm) {
    var cap = root.historyCap
    var t = root.tempHistory.slice()
    if (isFinite(tempC) && tempC >= 0) {
      t.push(Model.clamp((tempC - 20) / 70 * 100, 0, 100))
      if (t.length > cap) t.shift()
    }
    root.tempHistory = t

    var f = root.fanHistory.slice()
    // >= 0 so a stopped-but-readable fan (0 rpm, rendered "idle") still
    // graphs as a flat baseline; -1 (no sensor) is never pushed.
    if (isFinite(fanRpm) && fanRpm >= 0) {
      f.push(Model.clamp(fanRpm / 6000 * 100, 0, 100))
      if (f.length > cap) f.shift()
    }
    root.fanHistory = f
  }

  function sample() {
    statFile.reload()
    var jiffies = Model.parseCpuJiffies(statFile.text())
    var stack = null
    if (jiffies) {
      stack = Model.cpuStack(_prevJiffies, jiffies)
      if (stack) cpuPercent = stack.busy
      _prevJiffies = jiffies
    }

    memFile.reload()
    var parsed = Model.parseMemory(memFile.text())
    if (parsed) memory = parsed

    root.pushHistory(stack, parsed)

    cpuinfoFile.reload()
    var mhz = Model.averageMhz(cpuinfoFile.text())
    cpuMhz = mhz > 0 ? mhz : -1

    loadFile.reload()
    load = Model.parseLoadAverage(loadFile.text())

    if (appleThermals) {
      sampleApple()
    } else {
      sampleGenericSensors()
    }

    if (gpuIsNvidia) {
      sampleNvidia()
      return
    }

    if (!gpuIsAgx) sampleGenericGpu()
  }

  function sampleGenericSensors() {
    if (cpuTempFile.path !== "") {
      cpuTempFile.reload()
      cpuTempC = readTemp(cpuTempFile)
    }

    if (fanOverrideFile.path !== "") {
      fanOverrideFile.reload()
      var overrideRpm = readNumber(fanOverrideFile, 0)
      var overrideText = String(fanOverrideFile.text()).trim()
      // -1 means unreadable/garbage, and empty means the publisher is absent
      // (a missing file reads as "") — both fall back. 0 is a real reading
      // (fan off), so it overrides and renders "idle" honestly.
      if (overrideRpm >= 0 && overrideText !== "") {
        fanRpm = overrideRpm
      } else {
        fanFile.reload()
        fanRpm = readNumber(fanFile, 0)
      }
    } else if (fanFile.path !== "") {
      fanFile.reload()
      fanRpm = readNumber(fanFile, 0)
    }

    root.pushSensorHistory(cpuTempC, fanRpm)
  }

  function sampleGenericGpu() {
    if (gpuBusyFile.path !== "") {
      gpuBusyFile.reload()
      gpuPercent = readNumber(gpuBusyFile, 0)
    }
    if (gpuTempFile.path !== "") {
      gpuTempFile.reload()
      gpuTempC = readTemp(gpuTempFile)
    }
    if (gpuPowerFile.path !== "") {
      gpuPowerFile.reload()
      gpuWatts = readNumber(gpuPowerFile, 1000000)
    }
    if (gpuFanFile.path !== "") {
      gpuFanFile.reload()
      gpuRpm = readNumber(gpuFanFile, 0)
    }
    if (gpuClockFile.path !== "") {
      gpuClockFile.reload()
      gpuMhz = readNumber(gpuClockFile, 1000000)
    }
    if (gpuVramUsedFile.path !== "") {
      gpuVramUsedFile.reload()
      gpuVramUsedBytes = readNumber(gpuVramUsedFile, 0)
    }
    if (gpuVramTotalFile.path !== "") {
      gpuVramTotalFile.reload()
      gpuVramTotalBytes = readNumber(gpuVramTotalFile, 0)
    }
  }

  function sampleNvidia() {
    if (nvidiaProcess.running) return
    // fan.speed is deliberately not queried: nvidia-smi reports it as a
    // percent, not RPM, so it cannot feed the RPM graphs or thresholds.
    nvidiaProcess.command = ["nvidia-smi",
                             "--query-gpu=utilization.gpu,temperature.gpu,memory.used,memory.total,power.draw,clocks.current.graphics",
                             "--format=csv,noheader,nounits",
                             "--id=" + String(gpuInfo.index !== undefined ? gpuInfo.index : 0)]
    nvidiaProcess.running = true
  }

  function applyNvidia(raw) {
    if (gpuIsAgx) return
    var sample = Model.parseNvidia(raw)
    if (!sample) return
    gpuPercent = sample.busy
    gpuTempC = sample.tempC
    gpuWatts = sample.watts
    gpuVramUsedBytes = sample.vramUsedBytes
    gpuVramTotalBytes = sample.vramTotalBytes
    gpuMhz = sample.mhz
  }

  // ----------------------------------------------------------------- files
  //
  // blockAllReads makes reload() synchronous: without it text() returns the
  // previous tick's contents. Keep the existing synchronous behavior for
  // the original generic paths. Apple sensor I/O stays in thermalProbe.

  FileView { id: statFile; path: "/proc/stat"; blockAllReads: true; printErrors: false }
  FileView { id: memFile; path: "/proc/meminfo"; blockAllReads: true; printErrors: false }
  FileView { id: cpuinfoFile; path: "/proc/cpuinfo"; blockAllReads: true; printErrors: false }
  FileView { id: loadFile; path: "/proc/loadavg"; blockAllReads: true; printErrors: false }

  FileView {
    id: cpuTempFile
    path: !root.appleThermals && root.cpuInfo && root.cpuInfo.tempPath ? String(root.cpuInfo.tempPath) : ""
    blockAllReads: true
    printErrors: false
  }

  FileView {
    id: fanFile
    path: !root.appleThermals && root.hasFan ? String(root.fanInfo.path) : ""
    blockAllReads: true
    printErrors: false
  }

  // Optional user-supplied fan RPM source (plain integer, one line). When it
  // returns a positive number it overrides the probed hwmon fan input — for
  // machines whose firmware lies about fan speed (e.g. HP 250 G9, where the
  // WMI fan query is zeroed and hp-wmi fan*_input permanently reads 0;
  // kernel bug 221149) an external root helper can publish the real tach
  // here (see README "Fan override").
  FileView {
    id: fanOverrideFile
    // Wait for discovery to keep Apple overrides off the GUI thread. A
    // failed probe must still allow a standalone generic RPM publisher.
    path: root.discoveryFinished && !root.appleThermals ? root.fanOverridePath : ""
    blockAllReads: true
    printErrors: false
  }

  // A GPU sensor the card does not expose leaves its path empty, and sample()
  // skips it — the widget then renders a dash rather than a fake zero.
  FileView {
    id: gpuBusyFile
    path: root.hasGpu && !root.gpuIsAgx && root.gpuInfo.busyPath ? String(root.gpuInfo.busyPath) : ""
    blockAllReads: true
    printErrors: false
  }
  FileView {
    id: gpuTempFile
    path: root.hasGpu && !root.gpuIsAgx && root.gpuInfo.tempPath ? String(root.gpuInfo.tempPath) : ""
    blockAllReads: true
    printErrors: false
  }
  FileView {
    id: gpuPowerFile
    path: root.hasGpu && !root.gpuIsAgx && root.gpuInfo.powerPath ? String(root.gpuInfo.powerPath) : ""
    blockAllReads: true
    printErrors: false
  }
  FileView {
    id: gpuFanFile
    path: root.hasGpu && !root.gpuIsAgx && root.gpuInfo.fanPath ? String(root.gpuInfo.fanPath) : ""
    blockAllReads: true
    printErrors: false
  }
  FileView {
    id: gpuClockFile
    path: root.hasGpu && !root.gpuIsAgx && root.gpuInfo.clockPath ? String(root.gpuInfo.clockPath) : ""
    blockAllReads: true
    printErrors: false
  }
  FileView {
    id: gpuVramUsedFile
    path: root.hasGpu && !root.gpuIsAgx && root.gpuInfo.vramUsedPath ? String(root.gpuInfo.vramUsedPath) : ""
    blockAllReads: true
    printErrors: false
  }
  FileView {
    id: gpuVramTotalFile
    path: root.hasGpu && !root.gpuIsAgx && root.gpuInfo.vramTotalPath ? String(root.gpuInfo.vramTotalPath) : ""
    blockAllReads: true
    printErrors: false
  }

  // ------------------------------------------------------------- processes

  Process {
    id: thermalProbe
    property string card: ""
    property string overridePath: ""
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyApple(text)
    }
    stderr: StdioCollector { waitForEnd: true }
  }

  Process {
    id: probeProcess
    stdout: StdioCollector {
      id: probeOut
      waitForEnd: true
      onStreamFinished: {
        root.probe = Model.parseProbe(text)
        root.discoveryFinished = true
        // Sensor paths only become known here, so take the first real sample
        // once they land instead of waiting out a whole interval.
        root.sample()
      }
    }
    stderr: StdioCollector { waitForEnd: true }
  }

  Process {
    id: nvidiaProcess
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.applyNvidia(text) }
    stderr: StdioCollector { waitForEnd: true }
  }

  // proc-probe surveys hundreds of /proc directories over about a second;
  // doing that in-process on a timer would freeze the shell. Its report is
  // on stdout, so the collector waits for the whole run and the service
  // replaces processReport atomically when it lands.
  Process {
    id: procProbe
    stdout: StdioCollector {
      id: procProbeOut
      waitForEnd: true
      onStreamFinished: root.processReport = Model.parseProcessReport(text)
    }
    stderr: StdioCollector { waitForEnd: true }
  }

  // A confirmed destructive action, requested from the panel only after an
  // explicit in-panel Yes. The panel gates it to processes owned by the
  // desktop user and refuses pid <= 1 here as a second line of defence.
  Process {
    id: killProc
    stdout: StdioCollector { waitForEnd: true }
    stderr: StdioCollector { waitForEnd: true }
  }

  function refreshProcesses() {
    if (!active || procProbe.running) return
    // No HW_TOP_N override: the probe over-fetches 15 rows and the panel caps
    // to topProcessCount (max 5), so lowering the cap costs nothing.
    procProbe.command = [root.procProbePath]
    procProbe.running = true
  }

  // `signal` is "term" (the graceful quit) or "kill" (SIGKILL). Only the
  // panel's confirmed actions reach this point; nothing here inspects the pid.
  function killProcess(pid, signal) {
    if (!isFinite(pid) || pid <= 1) return
    var sig = signal === "kill" ? "KILL" : "TERM"
    killProc.command = ["kill", "-" + sig, String(pid)]
    killProc.running = true
  }

  Timer {
    id: procProbeTimer
    interval: root.processIntervalSec * 1000
    running: root.active
    repeat: true
    onTriggered: root.refreshProcesses()
  }

  // -------------------------------------------------------------- lifetime

  Timer {
    interval: root.intervalSec * 1000
    running: root.active
    repeat: true
    onTriggered: root.sample()
  }

  // CPU usage needs two samples. Take the second one shortly after startup so
  // the widget shows a real number immediately rather than a dash.
  Timer {
    interval: 350
    running: root.active
    repeat: false
    onTriggered: root.sample()
  }

  // 1s history pusher: appends the latest readings from every history buffer
  // between full samples, keeping all four graphs at the same once-a-second
  // cadence and 60 samples deep. File reads still happen on intervalSec; the
  // in-between ticks duplicate the latest reading so the graphs glide.
  Timer {
    interval: 1000
    running: root.active
    repeat: true
    onTriggered: {
      function dup(arr) {
        var out = arr.slice()
        if (out.length > 0) out.push(out[out.length - 1])
        if (out.length > root.historyCap) out.shift()
        return out
      }
      root.cpuHistory = dup(root.cpuHistory)
      root.memHistory = dup(root.memHistory)
      root.tempHistory = dup(root.tempHistory)
      root.fanHistory = dup(root.fanHistory)
    }
  }

  function start() {
    if (!active || probeProcess.running) return
    sample()
    refreshProbe()
    refreshProcesses()
  }

  onActiveChanged: if (active) start()
  Component.onCompleted: start()
}
