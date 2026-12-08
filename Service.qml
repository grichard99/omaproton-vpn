import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import "Model.js" as Model

// Proton VPN state for the bar widget.
//
// Two polls with different costs drive this:
//
//   * nmcli (~10ms) runs on a short interval and owns the bar icon. The CLI
//     names its tunnel "ProtonVPN <server>" on device proton0, so this alone
//     answers "are we up, and where" without paying for the Python CLI.
//   * `protonvpn status` (~1s of Python start-up) runs only when the panel is
//     open, on demand, after an action, and when the tunnel comes or goes on
//     its own. It supplies the detail rows, which only the panel shows, so
//     nothing polls it while the panel is closed.
//
// `protonvpn connect` blocks for 30-60s, so every action is optimistic:
// _desired pins the UI to the requested state until reality agrees.
//
// Every subprocess is an argv list. The one place a value crosses a shell
// boundary is sign-in, where the username is whitelisted and single-quoted
// before it reaches the terminal launcher.
Item {
  id: root

  property var settings: ({})
  property bool panelOpen: false

  property bool installed: false
  property bool installing: false
  // The GTK app and the CLI share one backend and can't run at the same time;
  // a user who installed the app from Proton's site hits an opaque failure.
  property bool gtkAppInstalled: false

  property bool signedIn: false
  // `protonvpn info` costs ~1s, so signedIn is false-but-unknown until the
  // first probe lands. Without this the widget briefly claims "Signed out"
  // over a tunnel that is plainly up.
  property bool accountProbed: false
  property string account: ""
  property string plan: ""
  // The account's Proton tier from the client's server cache, -1 until read.
  // On Free (0) the CLI refuses every connect that names a place or asks for
  // Random: "Location selection is not available on the free plan". That is
  // Proton's rule, not a check we can or should route around, so the panel
  // says so up front with the same PLUS tag the paid features wear, and the
  // automatic reconnects ask for Fastest, which is the one connect Free has.
  property int maxTier: -1
  readonly property bool freePlan: maxTier === 0

  // nmcli-derived, fast
  property bool linkActive: false
  property string linkServer: ""

  // False after three nmcli polls in a row have failed. Until one succeeds
  // linkActive is not used, so the last thing nmcli said cannot stand in for
  // what is true now.
  property int _watchFailures: 0
  readonly property bool linkKnown: _watchFailures < 3
  // Counts every time nmcli reports the tunnel going up or down (or stops
  // answering). A `protonvpn status` run started under an older count
  // answers for an older moment.
  property int _linkGen: 0

  // `protonvpn status`-derived, slow
  property bool statusConnected: false
  // False until a status run succeeds, and again after one fails.
  property bool statusKnown: false
  property int _statusGen: 0
  property bool statusConnecting: false
  property string statusText: "Checking…"
  property string serverName: ""
  property string location: ""
  property var fields: []

  property var countries: []
  property bool countriesLoaded: false

  // Server drill-down for one country, read from the client's own cache.
  property var servers: []
  property string serversCountry: ""
  property string serversCountryName: ""
  property bool serversLoading: false

  // Every Proton city with coordinates, for the mini-map. From the client's
  // cache too, so it exists as soon as the user has connected once.
  property var cities: []
  property bool citiesLoaded: false
  // {code, city, lat, lon} for the server we're on, or null.
  property var currentPlace: null
  property string _locatePending: ""
  property string _relocated: ""

  // Tunnel throughput, from the kernel's own counters for the tunnel
  // interface (/sys/class/net/<dev>/statistics). Sampled once a second, only
  // while the panel is open and a tunnel is up, zero cost otherwise.
  property string linkDevice: ""
  property var rxHistory: []
  property var txHistory: []
  property real rxRate: 0
  property real txRate: 0
  property real sessionRx: 0
  property real sessionTx: 0
  property int uptimeSec: 0
  property real _lastRx: -1
  property real _lastTx: -1
  property real _lastSampleMs: 0
  property real _linkUpMs: 0
  readonly property int trafficSamples: 60

  // `protonvpn config list`, keyed by setting name.
  property var config: ({})
  property bool configLoaded: false
  readonly property bool killSwitchOn: String(config["kill-switch"] || "") === "standard"
  readonly property bool netShieldOn: configLoaded && String(config["netshield"] || "off") !== "off"
  readonly property bool portForwardingOn: configLoaded && String(config["port-forwarding"] || "off") === "on"
  // The only values setConfig() will ever pass to the CLI.
  readonly property var configValues: ({
    "kill-switch": ["off", "standard"],
    "netshield": ["off", "malware-only", "malware-ads-trackers"],
    "port-forwarding": ["off", "on"]
  })

  // The port Proton assigned on a P2P server, or "" when there isn't one.
  //
  // Proton hands it out over NAT-PMP on the tunnel gateway and drops the
  // mapping unless it's renewed, which is why Proton's guide runs natpmpc in
  // a loop. The CLI's own agent does the same exchange but only while a
  // `protonvpn` process is alive, so a bare `status` poll rarely completes
  // it. port.py is that exchange: while the switch is on and the tunnel is
  // up it runs every 45 s (the guide's cadence against a 60 s lifetime),
  // which both shows the port and keeps it. It's addressed to 10.2.0.1, the
  // gateway inside the tunnel, and nothing else. It is not pinned to the
  // tunnel device the way the Exit IP lookup is: portWanted is what keeps it
  // to times when the tunnel is up.
  property string forwardedPort: ""
  readonly property string portScriptPath: Qt.resolvedUrl("port.py").toString().replace(/^file:\/\//, "")
  readonly property bool portWanted: portForwardingOn && connected && linkActive && !busy

  onPortWantedChanged: {
    if (portWanted) refreshPort()
    else forwardedPort = ""
  }

  function refreshPort() {
    if (!portWanted || portProcess.running) return
    portProcess.command = ["python3", portScriptPath]
    portProcess.running = true
  }

  onConnectedChanged: {
    if (!connected) { forwardedPort = ""; activeProfile = "" }
    lookupExitIp()
  }

  // Copy is the only thing the widget ever does with the port.
  function copyForwardedPort() {
    if (forwardedPort === "") return
    Quickshell.execDetached(["wl-copy", "--", forwardedPort])
  }

  function copyServerIp() {
    if (serverIp === "") return
    Quickshell.execDetached(["wl-copy", "--", serverIp])
  }

  function copyExitIp() {
    if (exitIp === "") return
    Quickshell.execDetached(["wl-copy", "--", exitIp])
  }

  // Persisted across restarts: last few places connected to, and whether the
  // kill-switch nudge was dismissed. Location labels only, nothing secret.
  property var recents: []
  property bool nudgeDismissed: false
  // The Connections tab's lists fold behind their headers and stay however
  // they were last left. Countries start folded, it is a hundred and fifty
  // rows; Profiles and Recent are the quick picks, so they start open.
  property bool countriesExpanded: false
  property bool quickExpanded: true
  property bool profilesExpanded: true
  property bool recentsExpanded: true
  property bool stateLoaded: false

  // ── Profiles ────────────────────────────────────────────────────────────
  // A named place to connect to, in a colour of the theme: {id, name, color,
  // args, title, subtitle}. `color` is the name of a theme colour ("blue",
  // "magenta"…), never a hex value, so a profile keeps its role across theme
  // switches: blue in Tokyo Night is a different blue in Nord, and that is
  // the point. `args` is the same argv a recent carries, plus the feature
  // flags, and `title`/`subtitle` describe the place the way Recent would.
  property var profiles: []
  readonly property var profileColors: ["accent", "red", "yellow", "green", "cyan", "blue", "magenta"]
  readonly property int profileNameMax: 32
  // The profile the live connection was started from, or "". Not persisted:
  // after a restart the tunnel is the tunnel, and no profile claims it.
  property string activeProfile: ""
  readonly property var activeProfileEntry: {
    if (activeProfile === "") return null
    for (var i = 0; i < profiles.length; i++) if (profiles[i].id === activeProfile) return profiles[i]
    return null
  }

  // ── Always On ───────────────────────────────────────────────────────────
  // One invariant, not a set of triggers: if the switch is on and the tunnel
  // isn't up, bring it up. Signing in, joining a network and a dropped tunnel
  // are all just moments when that stops being true, so the nmcli poll that
  // already runs for the bar icon is the whole mechanism. No second watcher,
  // no second process, nothing to keep in sync.
  //
  // The CLI has no always-on mode of its own, and NetworkManager can't own it
  // either: the CLI re-creates its WireGuard profile on every connect, so an
  // NM autoconnect flag would only fight it.
  property bool autoConnect: false
  // Set when an automatic connect fails, so the next attempt falls back to
  // Fastest instead of retrying a server that is full or gone, forever.
  property bool _autoPinFailed: false
  // Don't retry a failed connect on the very next poll: `protonvpn connect`
  // against a dead network fails slowly and there is no point hammering it.
  readonly property int autoRetryMs: 30000
  property real _autoNextMs: 0
  // True while the in-flight connect was started by the reconciler rather
  // than a click, so only its failures arm the retry delay.
  property bool _autoAttempt: false

  readonly property bool autoReady: installed && signedIn && accountProbed && stateLoaded && autoConnect
  readonly property string stateDir: (Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state")) + "/omarchy-protonvpn"
  readonly property string statePath: stateDir + "/state.json"

  readonly property string scriptPath: Qt.resolvedUrl("servers.py").toString().replace(/^file:\/\//, "")
  readonly property string appsScriptPath: Qt.resolvedUrl("apps.py").toString().replace(/^file:\/\//, "")

  property string actionStatus: ""
  property string lastError: ""
  property string pendingLabel: ""

  // -1 = follow reality; 0/1 = a requested state still catching up.
  property int _desired: -1
  // Set when we asked for the tunnel to go down, so the drop isn't reported
  // as a failure.
  property bool _expectDown: false
  // What the in-flight connect was asked for, recorded to recents on success.
  property var _target: null
  // When the last action finished, and when the in-flight link poll started.
  // A poll that began before the action ended carries pre-action data, so it
  // must not be used to decide whether the action took effect.
  property real _actionEndedMs: 0
  property real _watchStartedMs: 0
  property string _configKey: ""
  property string _configValue: ""

  // Whether there is a tunnel right now. NetworkManager is asked every few
  // seconds and sees a drop at once, so while it answers it decides alone.
  // The CLI's own record lags: for a few seconds after a drop `protonvpn
  // status` still says Connected, and letting that through put Protected
  // back on screen over no tunnel. The CLI only decides when nmcli can't.
  readonly property bool observedUp: linkKnown ? linkActive : statusConnected
  readonly property bool connected: _desired === -1 ? observedUp : (_desired === 1)
  // What has been observed, never what was asked for. The icons use this, so
  // they are not solid before there is a tunnel, or dim while one is still up.
  readonly property bool tunnelUp: observedUp
  readonly property bool busy: actionProcess.running || connectProcess.running

  // Every `protonvpn` call is a fresh Python process that loads, and may
  // rewrite, Proton's shared 24MB server cache. The CLI takes no lock on it:
  // two processes refreshing at once can race and leave every server in that
  // file marked down, at which point the CLI refuses to pick a server at all
  // ("No servers found matching criteria") until the list is refetched, which
  // it will not do while its own copy looks fresh.
  //
  // So the read-only probes take turns, and stand aside while an action the
  // person asked for is running. Actions are already serialized by `busy`.
  // This also cuts a connect from ~9-15 CLI processes down to one.
  // Deliberately a plain flag, not a binding over the Process objects. A
  // binding does not re-evaluate between two statements of the same function,
  // so refresh()'s `refreshStatus(); refreshAccount();` would both read "not
  // busy" and start together: exactly the pair that raced and corrupted the
  // cache. This is set the instant a probe launches and cleared when it exits.
  property bool _probeRunning: false
  readonly property bool cliBusy: _probeRunning || busy
  // One flag per probe that stepped aside, so each is retried rather than
  // lost. Deliberately not a single shared flag: the two frequent probes
  // (status, info) always have work to do, so a shared flag lets them take
  // the slot forever and starve the country and config loads.
  property bool _wantStatus: false
  property bool _wantAccount: false
  property bool _wantCountries: false
  property bool _wantConfig: false
  readonly property bool _probesPending: _wantStatus || _wantAccount || _wantCountries || _wantConfig
  readonly property bool refreshing: statusProcess.running

  // Every read-only probe runs under coreutils `timeout`, because a CLI that
  // never returns would otherwise hold the probe slot forever: Quickshell's
  // Process has no kill, so onExited never fires, every later probe queues
  // behind it, and the panel sits on "Checking…" for good. The known way in
  // is a keyring with no default collection or a locked one: the CLI waits
  // on an unlock prompt that nobody sees when the widget spawned it (#52).
  //
  // Thirty seconds, not a couple, because `countries list` can be fetching
  // Proton's 24MB server list, and cutting that short costs more than a
  // slow answer. -k 5 follows up with SIGKILL if the CLI ignores SIGTERM.
  // Connect, disconnect and sign-out get longer limits of their own, below.
  readonly property int probeTimeoutSec: 30

  // The probe slot above only orders calls inside one Service, and there is
  // one Service per monitor: the bar draws a surface on every screen and each
  // gets its own widget. Two of them running `protonvpn` at the same moment
  // can both try to refresh the session token, and the one that loses makes
  // Proton's client library delete the whole stored session, the winner's
  // good token included. The tunnel stays up, but the CLI reports signed out
  // until `protonvpn signin` is run again (#75).
  //
  // So every `protonvpn` call, from every monitor and the sign-in terminal,
  // takes one lock file first and the calls queue instead of overlapping.
  // A probe waits a few seconds at most and then exits with cliLockBusy
  // rather than holding its slot behind someone else's minute-long connect;
  // that answer means "ask again", never "failed".
  readonly property string cliLockPath: (Quickshell.env("XDG_RUNTIME_DIR") || stateDir) + "/omarchy-protonvpn-cli.lock"
  readonly property int cliLockWaitSec: 10
  readonly property int cliLockBusy: 75
  function lockBusy(exitCode) { return exitCode === cliLockBusy }

  // The timeout sits inside the lock so the wait doesn't eat into the CLI's
  // own thirty seconds.
  function probeCommand(args) {
    return ["flock", "-w", String(cliLockWaitSec), "-E", String(cliLockBusy), cliLockPath,
            "timeout", "-k", "5", String(probeTimeoutSec), "protonvpn"].concat(args)
  }
  // Connect, disconnect and sign-out: three minutes to get the lock, then four
  // to run. A real connect takes up to about a minute.
  //
  // -F makes flock become `timeout` instead of starting it as a child, so the
  // watchdog's signal reaches the process that can end the CLI. The lock is
  // still held until the CLI itself is gone.
  readonly property int actionLockWaitSec: 180
  readonly property int actionTimeoutSec: 240
  function actionCommand(args) {
    return ["flock", "-F", "-w", String(actionLockWaitSec), "-E", String(cliLockBusy), cliLockPath,
            "timeout", "-k", "5", String(actionTimeoutSec), "protonvpn"].concat(args)
  }
  // An Always On reconnect doesn't wait at all. Every monitor's widget sees
  // the same drop on the same poll; whichever gets the lock reconnects, and
  // the others find the tunnel back up on their next look instead of
  // queueing a second connect behind the first.
  function autoConnectCommand(args) {
    return ["flock", "-F", "-n", "-E", String(cliLockBusy), cliLockPath,
            "timeout", "-k", "5", String(actionTimeoutSec), "protonvpn"].concat(args)
  }
  // What to say when an action was cut short, or "" when it wasn't. Nothing is
  // claimed about the tunnel: the fresh poll that follows shows what it is.
  // With flock -F a force-killed `timeout` arrives as signal 9, not as 137.
  function actionLimitText(exitCode, exitStatus, what) {
    if (_watchdogFired || probeStalled(exitCode) || (exitStatus !== 0 && exitCode === 9)) return what + " timed out"
    if (lockBusy(exitCode)) return "Proton VPN is busy, try again in a moment"
    return ""
  }
  // 124 is `timeout` giving up after SIGTERM, 137 after the SIGKILL.
  function probeStalled(exitCode) { return exitCode === 124 || exitCode === 137 }

  // Consecutive `protonvpn info` failures. One is a blip and is retried in
  // 5 s, as before. Three in a row means the CLI can't answer at all, so the
  // panel stops saying "Checking…", offers sign-in with the reason next to
  // it, and slows the retry to a minute rather than spawning a CLI (and a
  // new keyring client) every few seconds forever.
  property int _accountFailures: 0
  readonly property int accountGiveUpAfter: 3
  // Which config key is mid-change, "" when nothing is, and the value it's
  // heading for. A click costs two CLI runs, `config set` then the `config
  // list` re-read that confirms it, about 1.4s of CLI startup between them,
  // and the switch can't move until the second lands. Rather than throw the
  // knob early and hope, the row keeps showing the value the CLI last
  // reported and says what it's doing, the same way displayStatus says
  // "Connecting…". Cleared by the re-read, so it covers both runs.
  property string configPending: ""
  property string configPendingValue: ""

  // "" unless that row is the one mid-change.
  function configPendingLabel(key) {
    if (configPending !== key) return ""
    return configPendingValue === "off" ? "Turning off…" : "Turning on…"
  }

  readonly property int watchIntervalSec: intSetting("watchIntervalSec", 4, 2, 60)
  readonly property bool notificationsOn: String(setting("notifications", "on")) !== "off"

  // The server line from nmcli is live even mid-`connect`; prefer it, and fall
  // back to the status parse when the link is down.
  readonly property string displayServer: linkActive && linkServer !== "" ? linkServer : serverName
  // Observed state outranks account state: a live tunnel is a fact, while
  // signedIn is unknown until the first probe returns.
  readonly property string displayStatus: {
    if (!installed) return "Not installed"
    if (busy && pendingLabel !== "") return pendingLabel
    if (connected) return "Protected"
    if (statusConnecting) return "Connecting…"
    // Neither nmcli nor the CLI has answered, so nothing here can say whether
    // there is a tunnel.
    if (!linkKnown && !statusKnown) return "Status unknown"
    if (!accountProbed) return "Checking…"
    if (!signedIn) return "Signed out"
    return "Not protected"
  }

  function setting(name, fallback) {
    var value = settings ? settings[name] : undefined
    return value === undefined || value === null ? fallback : value
  }

  function intSetting(name, fallback, min, max) {
    var n = parseInt(String(setting(name, fallback)), 10)
    if (!isFinite(n)) n = fallback
    if (n < min) n = min
    if (n > max) n = max
    return n
  }

  function refresh() {
    if (!installed) {
      probeInstalled()
      return
    }
    watchLink()
    // Account first: `signedIn` gates the map, the tabs and every setting, so
    // probing it before the detail rows is what stops the panel looking empty
    // for the first few seconds after a shell restart.
    refreshAccount()
    refreshStatus()
  }

  function probeInstalled() {
    if (!whichProcess.running) {
      whichProcess.command = ["which", "protonvpn"]
      whichProcess.running = true
    }
    if (!pacmanProcess.running) {
      pacmanProcess.command = ["pacman", "-Q", "proton-vpn-gtk-app"]
      pacmanProcess.running = true
    }
  }

  // Omarchy's own installer flow: a floating terminal owns the password prompt,
  // so the shell process never touches privileges.
  function installCli() {
    if (installed || installing) return
    installing = true
    lastError = ""
    Quickshell.execDetached(["omarchy-install-app", "Proton VPN CLI", "proton-vpn-cli"])
    installWatch.restart()
  }

  function watchLink() {
    if (watchProcess.running) return
    _watchStartedMs = Date.now()
    watchProcess.command = ["timeout", "-k", "2", "10", "nmcli", "-t", "-f", "NAME,TYPE,DEVICE,STATE", "connection", "show", "--active"]
    watchProcess.running = true
  }

  function refreshStatus() {
    if (!installed) return
    if (cliBusy) { _wantStatus = true; return }
    _probeRunning = true
    _statusGen = _linkGen
    statusProcess.command = probeCommand(["status"])
    statusProcess.running = true
  }

  function refreshAccount() {
    if (!installed) return
    if (cliBusy) { _wantAccount = true; return }
    _probeRunning = true
    accountProcess.command = probeCommand(["info"])
    accountProcess.running = true
  }

  function loadCountries(force) {
    if (!installed || !signedIn) return
    if (countriesLoaded && force !== true) return
    if (cliBusy) { _wantCountries = true; return }
    _probeRunning = true
    countriesProcess.command = probeCommand(["countries", "list"])
    countriesProcess.running = true
  }

  function loadConfig() {
    // Nothing left to wait for, and no re-read coming to clear it.
    if (!installed || !signedIn) { configPending = ""; configPendingValue = ""; return }
    if (cliBusy) { _wantConfig = true; return }
    _probeRunning = true
    configProcess.command = probeCommand(["config", "list"])
    configProcess.running = true
  }

  // Both key and value must be in configValues; anything else is dropped.
  //
  // Refuses while a change is still settling, so a second click (or an Enter
  // from the keyboard cursor, which doesn't go through the row's `enabled`)
  // can't send a contradicting `config set` at a value the panel hasn't been
  // told about yet.
  function setConfig(key, value) {
    if (configPending !== "" || setConfigProcess.running) return
    applyConfig(key, value)
  }

  // The set itself, without the in-flight guard, so the NetShield step-down
  // below can hand off from one failed attempt straight into the next.
  function applyConfig(key, value) {
    var allowed = configValues[key]
    if (!allowed || allowed.indexOf(value) === -1) return
    if (!installed || !signedIn) return
    _configKey = key
    _configValue = value
    configPending = key
    configPendingValue = value
    lastError = ""
    // Timed like a probe: a hung `config set` would hold configPending, and
    // with it every switch on the Protection tab, forever.
    setConfigProcess.command = probeCommand(["config", "set", key, value])
    setConfigProcess.running = true
  }

  // ── Split tunneling ─────────────────────────────────────────────────────
  // Proton has no CLI command for this, so the widget edits Proton's own
  // settings file. That is the only file we write that isn't ours, so the
  // rules are strict: read it fresh, change nothing outside
  // `features.split_tunneling`, hand every other key back exactly as found,
  // and never create the file. A missing or unreadable file means Proton
  // has not run here yet, and we say so rather than invent one.
  //
  // Nothing pushes the file at the daemon on its own. The connector reads it
  // whenever it starts, so the `protonvpn status` we already run is what
  // applies a change to a live tunnel; with the tunnel down it lands on the
  // next connect either way.
  //
  // Two limits come from Proton, not from us. Split tunneling is skipped
  // entirely while the kill switch is on, and an app that was already
  // running when the tunnel came up keeps using it until it restarts,
  // because sockets are marked as they are created.
  readonly property string protonSettingsPath:
    (Quickshell.env("XDG_CONFIG_HOME") || (Quickshell.env("HOME") + "/.config"))
    + "/Proton/VPN/settings.json"

  // The whole parsed file, or null when there isn't a readable one.
  property var protonSettings: null
  property bool splitLoaded: false
  // The last read found no file. The watch can't recover from that on its
  // own when Proton's directory didn't exist yet (a fresh install, before the
  // first sign in): there is nothing to watch, so the file Proton creates
  // later is never seen. watchTimer retries the read while this is set.
  property bool protonFileMissing: false
  property string splitError: ""

  readonly property bool splitAvailable: splitLoaded && protonSettings !== null
  // Blocked until the CLI has told us the kill switch is off, not merely
  // until it has told us it is on: an unread config is not permission to
  // write, and the row would otherwise be live for the second before the
  // first `config list` lands.
  readonly property bool splitBlocked: !configLoaded || killSwitchOn
  readonly property bool splitOn: splitAvailable && splitSection()["enabled"] === true
  // Whether split tunneling is actually in force, which is not the same as
  // the flag in the file. With the kill switch on, Proton ignores the setting
  // entirely, and a switch sitting in the on position while nothing is being
  // split is the panel telling a comfortable lie. The setting itself is left
  // alone, so turning the kill switch back off brings it back with its apps.
  readonly property bool splitActive: splitAvailable && splitOn && !splitBlocked
  readonly property string splitMode: {
    var m = String(splitSection()["mode"] || "exclude")
    return m === "include" ? "include" : "exclude"
  }
  // App paths for the mode in force. Proton keeps a separate list per mode
  // and remembers both, so switching modes doesn't discard the other one.
  readonly property var splitApps: splitAppsFor(splitMode)

  function readProtonSettings(text) {
    var data = null
    try { data = JSON.parse(text) } catch (e) { data = null }
    // Unparsable is treated exactly like missing: we don't rewrite a file we
    // couldn't read, because that would throw away whatever is in it.
    protonSettings = (data && typeof data === "object" && data["features"]) ? data : null
    splitLoaded = true
  }

  function splitSection() {
    if (!protonSettings) return ({})
    var f = protonSettings["features"]
    var st = f ? f["split_tunneling"] : null
    return st ? st : ({})
  }

  function splitAppsFor(mode) {
    var byMode = splitSection()["config_by_mode"]
    var cfg = byMode ? byMode[mode] : null
    var paths = cfg ? cfg["app_paths"] : null
    if (!paths || typeof paths.length !== "number") return []
    var out = []
    for (var i = 0; i < paths.length; i++) out.push(String(paths[i]))
    return out
  }

  // What the Split tunneling row says under its label. Here rather than in
  // the panel because every branch of it is a state this file owns, the same
  // way configPendingLabel() is.
  function splitDescription() {
    if (!splitLoaded) return "Loading…"
    if (!splitAvailable) return "Sign in and connect once first"
    if (!configLoaded) return "Loading…"
    // One sentence for both cases: nothing "pauses" any more, so nothing
    // should hint that it will come back on its own.
    if (splitBlocked) return "Turn the Kill Switch off to use this"
    if (splitError !== "") return splitError
    if (!splitOn) return "Keep chosen apps off the VPN"
    var n = splitApps.length
    if (n === 0) return "No apps chosen yet"
    if (splitMode === "include")
      return n === 1 ? "Only 1 app uses the VPN" : "Only " + n + " apps use the VPN"
    return n === 1 ? "1 app skips the VPN" : n + " apps skip the VPN"
  }

  function applySplitSettings() {
    // Only a running connector reads the file, so this is what makes a
    // change take hold now instead of at the next connect.
    if (linkActive) refreshStatus()
  }

  // Every split tunneling change funnels through here, so the read-modify-
  // write rules live in exactly one place.
  //
  // `mutate` receives the current `features.split_tunneling` object and
  // changes it in place. Everything else in the file is whatever the last
  // read produced, untouched.
  // `evenWhenBlocked` is only for turning split tunneling off. Turning it on
  // while the kill switch is on would write a setting Proton ignores, but
  // turning it off is always honest, and is how the file is kept in step with
  // what the panel has been showing.
  function writeSplit(mutate, evenWhenBlocked) {
    if (!splitAvailable) return false
    // Proton ignores split tunneling entirely while the kill switch is on, so
    // a write then would be a setting that reads as live and does nothing.
    // Checked here rather than per caller, because the panel's rows are not
    // the only way in: the keyboard cursor calls these functions directly.
    if (splitBlocked && evenWhenBlocked !== true) return false
    // The CLI rewrites this same file, so never write across one of its runs.
    if (busy || setConfigProcess.running || configPending !== "") return false

    var raw = protonFile.text()
    var data = null
    try { data = JSON.parse(raw) } catch (e) { data = null }
    if (!data || typeof data !== "object" || !data["features"]) {
      splitError = "Could not read Proton's settings"
      return false
    }

    var st = data["features"]["split_tunneling"]
    if (!st || typeof st !== "object") {
      splitError = "Could not read Proton's settings"
      return false
    }
    if (!st["config_by_mode"]) {
      st["config_by_mode"] = {
        "exclude": { "mode": "exclude", "app_paths": [], "ip_ranges": [] },
        "include": { "mode": "include", "app_paths": [], "ip_ranges": [] }
      }
    }

    mutate(st)
    splitError = ""
    // Proton writes this file with an indent of 4; match it so a diff after
    // one of our writes shows the one section that changed and nothing else.
    protonFile.setText(JSON.stringify(data, null, 4))
    protonSettings = data
    applySplitSettings()
    return true
  }

  function toggleSplitTunnel() {
    var on = !splitOn
    writeSplit(function(st) { st["enabled"] = on })
  }

  function setSplitMode(mode) {
    if (mode !== "exclude" && mode !== "include") return
    if (mode === splitMode) return
    writeSplit(function(st) { st["mode"] = mode })
  }

  // The panel hands back the full selection rather than one add or remove,
  // which is what MultiSelect emits and what settings.json stores anyway.
  //
  // Paths are only ever accepted from the installed-app scan, so a path that
  // isn't absolute never reaches the file. Anything else is dropped rather
  // than repaired: this is Proton's file, and a guess about what someone
  // meant is worse than ignoring it.
  function setSplitApps(paths) {
    var clean = []
    var seen = ({})
    var arr = (paths && typeof paths.length === "number") ? paths : []
    for (var i = 0; i < arr.length; i++) {
      var p = String(arr[i])
      if (p.charAt(0) !== "/" || p.indexOf("\u0000") !== -1) continue
      if (seen[p]) continue
      seen[p] = true
      clean.push(p)
    }
    var mode = splitMode
    writeSplit(function(st) { st["config_by_mode"][mode]["app_paths"] = clean })
  }

  // Proton refuses a kill switch change while a tunnel is up: `config set
  // kill-switch` answers "Disconnect before changing Kill Switch". A switch
  // you can only use while disconnected isn't a switch, and Always On makes
  // it worse, since disconnecting by hand is undone within a few seconds.
  //
  // So a click while connected does the whole thing: drop the tunnel, change
  // the setting, put the tunnel back where it was. Always On is held off
  // across it, otherwise it would reconnect into the middle and the change
  // would fail exactly the way it does by hand.
  property bool _ksCycle: false
  property string _ksValue: ""
  property var _ksReturn: null

  function toggleKillSwitch() {
    // The mirror of the check in writeSplit(): Proton ignores split tunneling
    // whenever the kill switch is on, so the two are mutually exclusive and
    // each one locks the other. Here rather than on the row, because the
    // keyboard cursor calls this directly and never sees `enabled`.
    if (splitActive) return
    var value = killSwitchOn ? "off" : "standard"

    // For as long as the kill switch has been on, the panel has shown split
    // tunneling as off, because Proton was ignoring it. The flag in Proton's
    // file can still say otherwise, and turning the kill switch off would
    // then bring split tunneling back on its own, which reads as a switch
    // flipping itself. So make the file agree with what the panel has been
    // saying. Both app lists are untouched, so one click puts it back.
    if (value === "off" && splitOn) {
      writeSplit(function(st) { st["enabled"] = false }, true)
    }
    // Nothing to work around while the tunnel is down: one CLI call, as before.
    if (!connected && !linkActive) { setConfig("kill-switch", value); return }
    if (_ksCycle || configPending !== "" || busy) return

    _ksCycle = true
    _ksValue = value
    // Back to where we are now, rather than to whatever Fastest picks later.
    _ksReturn = (!freePlan && recents.length > 0 && Array.isArray(recents[0].args)) ? recents[0] : null
    // The row says "Turning off…" from the first click to the last step, the
    // same words the one-call path uses. From the outside this is one change
    // that takes longer, not three things happening to you.
    configPending = "kill-switch"
    configPendingValue = value
    disconnect()
  }

  // Called when the tunnel is down and the setting has been written, whether
  // or not it succeeded: leaving someone disconnected because their kill
  // switch change failed would be the worse half of a bad trade.
  function ksCycleFinish() {
    _ksCycle = false
    var target = _ksReturn
    _ksReturn = null
    // Starting a connect clears lastError, so a failed setting's message has
    // to be carried across it. The tunnel coming back up is not evidence the
    // change worked, and that is exactly when someone needs to be told.
    var carried = lastError
    if (target) connectTo(target.args, "Reconnecting to " + target.title + "…", target, false)
    else connectTo([], "Reconnecting to fastest…", null, false)
    if (carried !== "") lastError = carried
  }
  // Full protection first; the CLI refuses ads/trackers on a free plan and
  // the retry below steps down to malware-only.
  function toggleNetShield() { setConfig("netshield", netShieldOn ? "off" : "malware-ads-trackers") }
  function togglePortForwarding() { setConfig("port-forwarding", portForwardingOn ? "off" : "on") }

  function dismissNudge() {
    nudgeDismissed = true
    saveState()
  }

  function toggle() {
    if (!installed || busy) return
    // A live tunnel is proof of a session, so never send an already-signed-in
    // user to a sign-in prompt just because the account probe is stale or
    // briefly failed. Only offer sign-in once we've probed AND there's no link.
    if (!signedIn && !connected) {
      if (accountProbed) signIn("")
      else refreshAccount()
      return
    }
    if (connected) disconnect()
    else connectTo([], "Connecting to fastest…", null)
  }

  // target: {key, title, subtitle, args} recorded to recents on success, or
  // null for quick actions that are already one click away.
  // Whether the current connection was asked for with the P2P row: most
  // servers permit P2P, so the panel only headlines it when that's what you
  // clicked. Not persisted; after a restart the header shows the name.
  property bool p2pRequested: false
  readonly property bool currentP2p: !!(currentPlace && currentPlace.p2p === true)
  // The address this computer connects to, from servers.py --locate. On
  // Secure Core that is the entry hop.
  readonly property string serverIp: currentPlace && currentPlace.name === displayServer
                                     ? Model.cleanIpv4(currentPlace.ip) : ""

  // The address websites see. A server sends traffic out from a different
  // address than the one you connect to, and that one is in no file on disk,
  // so it has to be asked for: one plain-text request to ip.me, pinned to the
  // tunnel device so it cannot leave any other way (with the tunnel gone,
  // curl fails instead of asking over the bare connection).
  //
  // ip.me is owned by Proton and exists for exactly this: telling you which
  // address the internet sees you as. The domain is registered to Proton AG
  // (`whois ip.me`), the company already carrying this traffic, so no new
  // party learns anything. Asked by curl it answers with the
  // caller's address as one line of plain text and nothing else. Nothing is
  // sent to it beyond the request itself: no account, no identifier, no
  // parameters. All it can see is the VPN's exit address, which is what every
  // website sees anyway. Try it: `curl https://ip.me`.
  //
  // Asked once per connection, and only with the panel open over a settled
  // tunnel: never on a timer, never in the background. The answer is used
  // only if it is a plain IPv4 address (Model.cleanIpv4), shown in the Exit
  // IP row, and copied if that row is clicked. It is not stored or logged.
  property string exitIp: ""
  property string _exitIpFor: ""
  property string _exitIpAsked: ""
  property int _exitIpTries: 0
  readonly property string _exitIpKey: linkActive && linkDevice !== "" && linkServer !== ""
                                       ? linkDevice + "|" + linkServer : ""

  function lookupExitIp() {
    var key = _exitIpKey
    if (key !== _exitIpFor) {
      exitIp = ""
      _exitIpFor = key
      _exitIpTries = 0
      exitIpRetry.stop()
    }
    if (key === "" || !panelOpen || !connected || busy) return
    if (exitIp !== "" || exitIpProcess.running || exitIpRetry.running || _exitIpTries >= 3) return
    _exitIpTries++
    _exitIpAsked = key
    // --disable ignores any curlrc, --proto =https refuses anything but
    // HTTPS, --max-filesize refuses a reply larger than an address needs,
    // and --interface is what keeps the request inside the tunnel.
    exitIpProcess.command = ["curl", "--disable", "--ipv4", "--silent", "--max-time", "6",
                             "--proto", "=https", "--max-filesize", "64",
                             "--interface", linkDevice, "https://ip.me"]
    exitIpProcess.running = true
  }

  on_ExitIpKeyChanged: { lookupExitIp(); lookupDns() }

  // Where DNS lookups go. An address can be hidden while the list of every
  // site looked up still goes somewhere else, and plenty of setups carry a
  // resolver of their own beside the VPN's. The system resolver already
  // knows the answer, so this asks it about the tunnel device: local, no
  // network. Asked when the panel opens and when the tunnel changes. With
  // no answer (no tunnel, or a machine that doesn't use this resolver) the
  // row isn't shown.
  property string dnsServer: ""
  property bool dnsRouted: false
  readonly property bool customDns: !!(protonSettings && protonSettings["custom_dns"]
                                       && protonSettings["custom_dns"]["enabled"] === true)
  readonly property string dnsText: {
    if (dnsServer === "") return ""
    if (!dnsRouted) return "May bypass the VPN"
    return dnsServer + " · " + (customDns ? "Custom" : "Proton")
  }

  function lookupDns() {
    if (_exitIpKey === "") { dnsServer = ""; dnsRouted = false; return }
    if (!panelOpen || dnsProcess.running) return
    dnsProcess.command = ["resolvectl", "--no-pager", "status", linkDevice]
    dnsProcess.running = true
  }
  onBusyChanged: lookupExitIp()
  // Which Quick Connect row the current connection was asked with, or ""
  // for a named place: that row's glyph fills in while you are on it. A
  // feature-only profile counts as its row. Not persisted, like the above.
  property string quickRequested: ""

  function quickKeyOf(args) {
    var a = args || []
    for (var i = 0; i < a.length; i++) if (String(a[i]).charAt(0) !== "-") return ""
    if (a.indexOf("--p2p") !== -1) return "p2p"
    if (a.indexOf("--securecore") !== -1) return "securecore"
    if (a.indexOf("--tor") !== -1) return "tor"
    if (a.indexOf("--random") !== -1) return "random"
    return "fastest"
  }

  function connectTo(args, label, target, auto) {
    if (!installed || !signedIn || busy) return
    // Any connect that isn't a profile click ends the profile's claim.
    activeProfile = ""
    p2pRequested = args.indexOf("--p2p") !== -1
    quickRequested = quickKeyOf(args)
    _autoAttempt = auto === true
    _desired = 1
    _expectDown = false
    _target = target
    pendingLabel = label || "Connecting…"
    actionStatus = pendingLabel
    lastError = ""
    connectProcess.command = (_autoAttempt ? autoConnectCommand : actionCommand)(["connect"].concat(args || []))
    connectProcess.running = true
  }

  function connectFastest() { connectTo([], "Connecting to fastest…", null) }
  function connectRandom() { connectTo(["--random"], "Connecting to a random server…", null) }
  function connectP2P() { connectTo(["--p2p"], "Connecting to fastest P2P…", null) }
  function connectSecureCore() { connectTo(["--securecore"], "Connecting via Secure Core…", null) }
  function connectTor() { connectTo(["--tor"], "Connecting via Tor…", null) }

  function connectCountry(code, name) {
    var c = String(code || "").trim().toUpperCase()
    if (!/^[A-Z]{2}$/.test(c)) return
    var title = name || c
    connectTo(["--country", c], "Connecting to " + title + "…",
              { key: "country:" + c, title: title, subtitle: "Fastest server", args: ["--country", c] })
  }

  // `protonvpn connect <NAME>` takes precedence over every filter in the CLI's
  // own selection, so a named server connects exactly as asked. City and
  // country are only for the label people see.
  function connectServer(name, city, countryName) {
    var n = String(name || "").trim()
    // A name, never a flag: connectArg allows a leading dash for `--country`.
    if (!connectArg.test(n) || n.charAt(0) === "-") return
    var title = city || n
    var subtitle = [countryName, n].filter(function(s) { return s }).join(" · ")
    connectTo([n], "Connecting to " + title + "…",
              { key: "server:" + n, title: title, subtitle: subtitle, args: [n] })
  }

  function connectRecent(index) {
    var r = recents[index]
    if (!r || !Array.isArray(r.args)) return
    connectTo(r.args, "Connecting to " + r.title + "…", r)
  }

  // A profile connects like the row it was made from: a country or server
  // profile records that place to Recent, a feature-only one (P2P, Tor,
  // Fastest) records wherever the CLI landed, exactly as the quick rows do.
  function connectProfile(id) {
    var p = null
    for (var i = 0; i < profiles.length; i++) if (profiles[i].id === id) p = profiles[i]
    if (!p || busy) return
    var target = profileNamesPlace(p.args)
      ? { key: "args:" + p.args.join(" "), title: p.title, subtitle: p.subtitle, args: p.args }
      : null
    connectTo(p.args, "Connecting to " + p.name + "…", target)
    if (connectProcess.running) activeProfile = p.id
  }

  function profileNamesPlace(args) {
    for (var i = 0; i < args.length; i++) if (args[i].charAt(0) !== "-") return true
    return false
  }

  // Build the args and the place description from the editor's three
  // choices. `where` is "" (fastest), "random", "country:CC" or
  // "server:NAME"; `feature` is "", "p2p", "securecore" or "tor". A named
  // server takes precedence over every flag in the CLI, so a feature on a
  // server profile is dropped rather than stored as a lie.
  function buildProfile(id, name, color, where, feature, placeTitle, placeSubtitle) {
    var args = []
    var title = "Fastest"
    var subtitle = "Best server for your location"
    var w = String(where || "")
    if (w === "random") { args = ["--random"]; title = "Random"; subtitle = "Any available server" }
    else if (w.indexOf("country:") === 0) {
      var c = w.slice(8).toUpperCase()
      if (!/^[A-Z]{2}$/.test(c)) return null
      args = ["--country", c]
      title = countryName(c)
      subtitle = "Fastest server"
    } else if (w.indexOf("server:") === 0) {
      var n = w.slice(7)
      if (!connectArg.test(n) || n.charAt(0) === "-") return null
      args = [n]
      title = placeTitle || n
      subtitle = placeSubtitle || ""
      feature = ""
    }
    var flag = { p2p: "--p2p", securecore: "--securecore", tor: "--tor" }[feature]
    if (flag && w !== "random") {
      args.push(flag)
      var label = { p2p: "P2P", securecore: "Secure Core", tor: "Tor" }[feature]
      if (w === "") { title = "Fastest " + label; subtitle = label === "P2P" ? "Optimized for file sharing" : "Via " + label }
      else subtitle = subtitle === "" ? label : subtitle + " · " + label
    }
    return cleanProfile({ id: id, name: name, color: color, args: args, title: title, subtitle: subtitle })
  }

  // Upsert by id; a new profile gets a fresh id and goes last.
  function saveProfile(p) {
    var clean = cleanProfile(p)
    if (!clean) return false
    var next = profiles.slice()
    var found = false
    for (var i = 0; i < next.length; i++) if (next[i].id === clean.id) { next[i] = clean; found = true }
    if (!found) next.push(clean)
    profiles = next
    saveState()
    return true
  }

  function deleteProfile(id) {
    profiles = profiles.filter(function(p) { return p.id !== id })
    if (activeProfile === id) activeProfile = ""
    saveState()
  }

  function newProfileId() {
    return "p" + Date.now().toString(36) + Math.floor(Math.random() * 1e6).toString(36)
  }

  function loadServers(code, name) {
    var c = String(code || "").trim().toUpperCase()
    if (!installed || !/^[A-Z]{2}$/.test(c) || serversProcess.running) return
    serversCountry = c
    serversCountryName = name || c
    servers = []
    serversLoading = true
    serversProcess.command = ["python3", scriptPath, c, "80"]
    serversProcess.running = true
  }

  function loadCities(force) {
    if (!installed || citiesProcess.running) return
    if (citiesLoaded && force !== true) return
    citiesProcess.command = ["python3", scriptPath, "--cities"]
    citiesProcess.running = true
  }

  // Which city the connected server is in. Runs whenever the server name
  // changes; a lookup arriving mid-run is queued, not dropped.
  function locateServer(name) {
    var n = String(name || "").trim()
    if (n === "") { currentPlace = null; _locatePending = ""; _relocated = ""; return }
    if (currentPlace && currentPlace.name === n) return
    if (locateProcess.running) { _locatePending = n; return }
    locateProcess.command = ["python3", scriptPath, "--locate", n]
    locateProcess.running = true
  }

  onDisplayServerChanged: {
    _relocated = ""
    locateServer(displayServer)
    // A different server means a different port, or none.
    forwardedPort = ""
  }

  function countryName(code) {
    var c = String(code || "").toUpperCase()
    for (var i = 0; i < countries.length; i++) if (countries[i].code === c) return countries[i].name
    return c
  }

  function clearServers() {
    servers = []
    serversCountry = ""
    serversCountryName = ""
    serversLoading = false
  }

  function disconnect() {
    if (!installed || busy) return
    _desired = 0
    _expectDown = true
    trafficReset()
    pendingLabel = "Disconnecting…"
    _actionName = "Disconnect"
    actionStatus = ""
    lastError = ""
    actionProcess.command = actionCommand(["disconnect"])
    actionProcess.running = true
  }

  // Sign-in is interactive (password, then a TOTP token), so it has to happen
  // in a real terminal, the CLI only accepts them from a tty. The username
  // can be typed in the panel; with none given the terminal asks for it.
  function signIn(username) {
    var u = String(username || "").trim()
    var lock = Model.shellQuote(cliLockPath)
    var cmd
    if (u === "") {
      cmd = "read -rp 'Proton username: ' u && flock " + lock + " protonvpn signin \"$u\""
    } else if (Model.validUsername(u)) {
      cmd = "flock " + lock + " protonvpn signin " + Model.shellQuote(u)
    } else {
      lastError = "Usernames can only contain letters, numbers and . _ + @ -"
      return false
    }
    lastError = ""
    Quickshell.execDetached(["omarchy-launch-floating-terminal-with-presentation", cmd])
    signInWatch.restart()
    return true
  }

  function signOut() {
    if (!installed || busy) return
    // Signing out between the steps of a kill switch change ends the change:
    // there is no session left to set it in or reconnect with.
    _ksCycle = false
    _ksReturn = null
    _desired = 0
    _expectDown = true
    trafficReset()
    pendingLabel = "Signing out…"
    _actionName = "Sign-out"
    actionProcess.command = actionCommand(["signout"])
    actionProcess.running = true
  }

  function trafficReset() {
    rxHistory = []; txHistory = []
    rxRate = 0; txRate = 0
    sessionRx = 0; sessionTx = 0
    uptimeSec = 0
    _lastRx = -1; _lastTx = -1; _lastSampleMs = 0
    _linkUpMs = Date.now()
  }

  // sysfs files report a size of 0, so FileView reads them as empty; `cat`
  // reads until EOF and costs about a millisecond once a second.
  function trafficSample() {
    if (trafficProcess.running || linkDevice === "") return
    var base = "/sys/class/net/" + linkDevice + "/statistics/"
    trafficProcess.command = ["cat", base + "rx_bytes", base + "tx_bytes"]
    trafficProcess.running = true
  }

  function trafficApply(text) {
    var parts = String(text || "").trim().split(/\s+/)
    var rx = parseFloat(parts[0]), tx = parseFloat(parts[1])
    if (!isFinite(rx) || !isFinite(tx)) return
    var now = Date.now()
    if (_lastRx >= 0 && _lastSampleMs > 0) {
      var dt = Math.max(0.25, (now - _lastSampleMs) / 1000)
      var drx = Math.max(0, rx - _lastRx), dtx = Math.max(0, tx - _lastTx)
      rxRate = drx / dt; txRate = dtx / dt
      sessionRx += drx; sessionTx += dtx
      var h = rxHistory.slice(); h.push(rxRate); if (h.length > trafficSamples) h.shift(); rxHistory = h
      var g = txHistory.slice(); g.push(txRate); if (g.length > trafficSamples) g.shift(); txHistory = g
    }
    _lastRx = rx; _lastTx = tx; _lastSampleMs = now
    uptimeSec = _linkUpMs > 0 ? Math.floor((now - _linkUpMs) / 1000) : 0
  }

  // The plugin's own mark for the toast, written to the state dir in the
  // theme's accent colour so it wears every Omarchy theme like the widget
  // does, and rewritten whenever the theme changes. A themed-icon name was
  // the wrong tool here: most icon themes don't carry `network-vpn`, and
  // the shell drew Qt's missing-texture checkerboard in its place (#21).
  readonly property string notificationIconPath: stateDir + "/notification-icon.svg"
  readonly property string protonMarkPath: "m10.176 20.058.858-1.28 6.513-9.838c.57-.86.026-2.014-1.005-2.131L.378 4.95l8.373 15.055a.84.84 0 0 0 1.424.052h.001zM23.586 7.14l-9.662 14.61c-1.036 1.567-3.38 1.478-4.293-.162l-.093-.168c.3-.01.594-.086.855-.235a1.85 1.85 0 0 0 .612-.57l.86-1.28 6.516-9.844c.46-.694.525-1.56.173-2.314a2.375 2.375 0 0 0-1.899-1.364L.493 3.956l-.476-.054C-.163 2.392 1.101.95 2.784 1.143l18.991 2.16c1.856.21 2.835 2.289 1.812 3.838z"

  function writeNotificationIcon() {
    // Qt prints an opaque colour as #rrggbb and a translucent one as
    // #aarrggbb; SVG wants the former, so drop the alpha if present.
    var hex = String(Commons.Color.accent)
    if (hex.length === 9) hex = "#" + hex.slice(3)
    notificationIconFile.setText('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24">'
                                 + '<path fill="' + hex + '" d="' + protonMarkPath + '"/></svg>\n')
  }

  function notify(summary, body, urgency) {
    if (!notificationsOn) return
    // The panel already shows the state change in its header and map, so a
    // toast on top of it is noise. Only notify when the panel isn't open.
    if (panelOpen) return
    // Call org.freedesktop.Notifications.Notify directly instead of going
    // through notify-send or the omarchy-notification-send wrapper: one
    // process, no argv reparsing of the summary/body, and the omarchy-glyph
    // hint gives the shell a Nerd Font shield-lock to draw if the SVG isn't
    // there yet (first launch) or fails to load. Signature: app_name, replaces_id, app_icon, summary,
    // body, actions, hints, expire_timeout.
    var level = urgency === "critical" ? "2" : (urgency === "low" ? "0" : "1")
    Quickshell.execDetached(["busctl", "--user", "--", "call",
                             "org.freedesktop.Notifications", "/org/freedesktop/Notifications",
                             "org.freedesktop.Notifications", "Notify", "susssasa{sv}i",
                             "OmaProton VPN", "0", notificationIconPath, summary, Model.escapeMarkup(body),
                             "0",
                             "2", "urgency", "y", level, "omarchy-glyph", "s", "\udb81\udc98",
                             "-1"])
  }

  function applyStatus(raw) {
    var parsed = Model.parseStatus(raw)
    statusConnected = parsed.connected
    statusKnown = true
    statusConnecting = parsed.connecting
    statusText = parsed.statusText
    serverName = parsed.serverName
    location = parsed.location
    fields = parsed.fields
    reconcile()
  }

  // Drop the optimistic override as soon as the world agrees with it, and
  // also once the action that set it has finished, whatever the outcome.
  //
  // That second condition is not belt-and-braces. The override says "ignore
  // reality, this is where we're heading", and it used to be released only on
  // agreement. Always On can bring the tunnel straight back up as a
  // disconnect completes, so reality settles on the opposite of what was
  // asked, the two never agree, and the override latches for the rest of the
  // session: the panel reads "Not protected" over a live tunnel and the power
  // button starts connecting instead of disconnecting.
  //
  // Both callers run this against freshly polled state (nmcli in the link
  // watcher, `protonvpn status` in applyStatus), so releasing on !busy hands
  // the UI back to an observation, never to a stale one.
  // Drop the optimistic override as soon as the world agrees with it.
  //
  // It deliberately does NOT release while reality disagrees: during a connect
  // the link poll can still be reporting the old state, and releasing on that
  // flashes "Not protected" over a connect that is succeeding.
  function reconcile() {
    if (_desired === -1) return
    var real = observedUp
    if (real === (_desired === 1)) {
      _desired = -1
      pendingLabel = ""
      return
    }
    // Safety valve only, never part of a normal connect or disconnect. If the
    // world settles on the opposite of what was asked and stays there, the
    // override would otherwise hold the panel at a lie for the rest of the
    // session (a disconnect that something else immediately undoes leaves
    // "Not protected" over a live tunnel, and the power button then tries to
    // connect). Fifteen seconds is far longer than the few seconds a real
    // connect needs to settle, so this can never cause a flash.
    if (!busy && _actionEndedMs > 0 && Date.now() - _actionEndedMs > 15000) {
      _desired = -1
      pendingLabel = ""
    }
  }


  // The only argv a recent or profile may carry, which is exactly what the
  // panel itself builds: nothing (fastest), `--random`, `--country CC`, or a
  // server name like US-TX#572, and after anything but a server name one of
  // `--p2p`, `--securecore`, `--tor`. The state file is plain JSON under
  // $HOME, so it is checked on the way in rather than trusted on the way to
  // `protonvpn connect`: no other option can ride in on it. Anything that
  // doesn't fit is dropped, not repaired.
  readonly property var connectArg: /^[A-Za-z0-9#-]{1,64}$/
  readonly property var connectFeatures: ({ "--p2p": true, "--securecore": true, "--tor": true })

  function validConnectArgs(args) {
    if (!Array.isArray(args) || args.length > 3) return false
    for (var k = 0; k < args.length; k++) if (typeof args[k] !== "string") return false
    var i = 0
    var named = false
    if (args[0] === "--country") {
      if (!/^[A-Z]{2}$/.test(args[1] || "")) return false
      i = 2
    } else if (args[0] === "--random") {
      i = 1
    } else if (args.length > 0 && args[0].charAt(0) !== "-") {
      if (!connectArg.test(args[0])) return false
      named = true
      i = 1
    }
    if (i < args.length && !named && connectFeatures[args[i]] === true) i++
    return i === args.length
  }

  function cleanRecent(r) {
    if (!r || typeof r !== "object" || typeof r.key !== "string" || r.key.length > 96) return null
    if (!validConnectArgs(r.args)) return null
    return {
      key: r.key,
      title: Model.oneLine(r.title, 80),
      subtitle: Model.oneLine(r.subtitle, 120),
      args: r.args.slice()
    }
  }

  // Same rules as a recent for the argv, plus a name that fits on a row and
  // a colour that is one of the theme's names. Anything else is dropped.
  function cleanProfile(p) {
    if (!p || typeof p !== "object" || typeof p.id !== "string" || !/^[A-Za-z0-9]{1,24}$/.test(p.id)) return null
    var place = cleanRecent({ key: p.id, title: p.title, subtitle: p.subtitle, args: p.args })
    if (!place) return null
    var name = String(p.name || "").replace(/\s+/g, " ").trim().slice(0, profileNameMax)
    if (name === "") return null
    var color = profileColors.indexOf(p.color) !== -1 ? p.color : "accent"
    return { id: p.id, name: name, color: color, args: place.args, title: place.title, subtitle: place.subtitle }
  }

  function applyState(text) {
    // An empty re-read is as unusable as an unparseable one, see the catch.
    if (stateLoaded && String(text || "").trim() === "") return
    try {
      var s = JSON.parse(String(text || "{}"))
      recents = Array.isArray(s.recents) ? s.recents.slice(0, 3).map(cleanRecent).filter(Boolean) : []
      profiles = Array.isArray(s.profiles) ? s.profiles.slice(0, 24).map(cleanProfile).filter(Boolean) : []
      nudgeDismissed = s.killSwitchNudgeDismissed === true
      autoConnect = s.autoConnect === true
      countriesExpanded = s.countriesExpanded === true
      quickExpanded = s.quickExpanded !== false
      profilesExpanded = s.profilesExpanded !== false
      recentsExpanded = s.recentsExpanded !== false
    } catch (e) {
      // A re-read that can't be parsed changes nothing: saving defaults
      // over it from here would wipe every screen's profiles.
      if (stateLoaded) return
      // A first read that can't be parsed starts from defaults, and the next
      // save would replace the file. Keep what was there beside it first, so
      // a slip in a hand edit doesn't cost every profile.
      if (String(text || "").trim() !== "") stateBadFile.setText(String(text))
      recents = []
      profiles = []
      nudgeDismissed = false
      autoConnect = false
      countriesExpanded = false
      quickExpanded = true
      profilesExpanded = true
      recentsExpanded = true
    }
    stateLoaded = true
  }

  function saveState() {
    stateFile.setText(JSON.stringify({
      recents: recents,
      profiles: profiles,
      killSwitchNudgeDismissed: nudgeDismissed,
      autoConnect: autoConnect,
      countriesExpanded: countriesExpanded,
      quickExpanded: quickExpanded,
      profilesExpanded: profilesExpanded,
      recentsExpanded: recentsExpanded
    }))
  }

  function setCountriesExpanded(on) {
    if (countriesExpanded === on) return
    countriesExpanded = on
    saveState()
  }

  function setQuickExpanded(on) {
    if (quickExpanded === on) return
    quickExpanded = on
    saveState()
  }

  function setProfilesExpanded(on) {
    if (profilesExpanded === on) return
    profilesExpanded = on
    saveState()
  }

  function setRecentsExpanded(on) {
    if (recentsExpanded === on) return
    recentsExpanded = on
    saveState()
  }

  // ── Always On ───────────────────────────────────────────────────────────

  function toggleAutoConnect() {
    autoConnect = !autoConnect
    _autoNextMs = 0
    saveState()
    autoReconcile()
  }

  // Run on every link poll, and checked against the world as it is right now.
  //
  // Back to the top of Recent, which is the server we were last actually on,
  // however we got there. If that one fails it is skipped next time round, so
  // a server that is full or gone can't stall this forever.
  function autoReconcile() {
    if (!autoReady) return
    // The kill switch cycle drops the tunnel on purpose and puts it back
    // itself. Always On stepping in here is what made this impossible to do
    // by hand in the first place.
    if (_ksCycle) return
    if (connected || linkActive || busy) return
    // With nmcli not answering there is no way to tell a dropped tunnel from
    // a live one, and reconnecting over a live one would tear it down.
    if (!linkKnown) return
    if (_autoNextMs > 0 && Date.now() < _autoNextMs) return
    var t = recents.length > 0 && Array.isArray(recents[0].args) ? recents[0] : null
    if (t && !_autoPinFailed && !freePlan) connectTo(t.args, "Reconnecting to " + t.title + "…", t, true)
    else connectTo([], "Reconnecting to fastest…", null, true)
  }

  function recordRecent(target) {
    // Built from the CLI's confirmation line when no place was named, so it
    // goes through the same check as one read back from the state file.
    target = cleanRecent(target)
    if (!target || !target.key) return
    var next = [target]
    for (var i = 0; i < recents.length && next.length < 3; i++) {
      if (recents[i] && recents[i].key !== target.key) next.push(recents[i])
    }
    recents = next
    saveState()
  }

  Component.onCompleted: {
    // Owner-only, and fixed up on existing installs too: the file holds where
    // you've been connecting, which is nobody else's business on a shared box.
    Quickshell.execDetached(["install", "-d", "-m", "700", stateDir])
    refresh()
  }

  // The state dir is created by a detached process, so the icon is written
  // a moment later rather than racing it on a first launch.
  Timer {
    interval: 1000
    running: true
    repeat: false
    onTriggered: root.writeNotificationIcon()
  }

  Connections {
    target: Commons.Color
    function onAccentChanged() { root.writeNotificationIcon() }
  }

  onPanelOpenChanged: if (panelOpen) {
    refresh()
    loadCountries(false)
    loadConfig()
    // Up to three tries each time the panel is opened, not three for ever.
    if (exitIp === "") _exitIpTries = 0
    lookupExitIp()
    lookupDns()
  }

  Process {
    id: dnsProcess
    running: false
    command: []
    stdout: StdioCollector { id: dnsStdout; waitForEnd: true }
    onExited: function(exitCode) {
      var dns = exitCode === 0 && root._exitIpKey !== ""
        ? Model.parseDnsStatus(String(dnsStdout.text || "")) : { server: "", routed: false }
      root.dnsServer = dns.server
      root.dnsRouted = dns.routed
    }
  }

  Process {
    id: exitIpProcess
    running: false
    command: []
    stdout: StdioCollector { id: exitIpStdout; waitForEnd: true }
    onExited: function(exitCode) {
      // An answer for a tunnel that has since changed is not this one's.
      if (root._exitIpAsked !== root._exitIpKey) { root.lookupExitIp(); return }
      var ip = exitCode === 0 ? Model.cleanIpv4(String(exitIpStdout.text || "")) : ""
      if (ip !== "") root.exitIp = ip
      else if (root._exitIpTries < 3) exitIpRetry.restart()
    }
  }

  // A tunnel can be up a moment before it carries traffic.
  Timer {
    id: exitIpRetry
    interval: 3000
    onTriggered: root.lookupExitIp()
  }

  Process {
    id: trafficProcess
    running: false
    command: []
    stdout: StdioCollector { id: trafficStdout; waitForEnd: true }
    onExited: function(exitCode) { if (exitCode === 0) root.trafficApply(String(trafficStdout.text || "")) }
  }

  Timer {
    id: trafficTimer
    interval: 1000
    repeat: true
    running: root.panelOpen && root.linkActive && root.linkDevice !== ""
    triggeredOnStart: true
    onTriggered: root.trafficSample()
  }

  FileView {
    id: notificationIconFile
    path: root.notificationIconPath
    printErrors: false
    atomicWrites: true
  }

  Timer {
    interval: 45000
    repeat: true
    running: root.portWanted
    onTriggered: root.refreshPort()
  }

  Process {
    id: portProcess
    running: false
    command: []
    stdout: StdioCollector { id: portStdout; waitForEnd: true }
    onExited: function(exitCode) {
      var port = ""
      try {
        var out = exitCode === 0 ? JSON.parse(String(portStdout.text || "{}")) : {}
        if (out && out.port) port = String(out.port)
      } catch (e) { port = "" }
      // Digits only, or nothing: this is what goes to the clipboard.
      if (!/^[1-9][0-9]{0,4}$/.test(port)) port = ""
      // A missed renewal (one timeout) shouldn't blank the row for 45 s; a
      // server change already clears it, and no port on a non-P2P server
      // stays "" because nothing ever set it.
      if (port !== "" || !root.portWanted) root.forwardedPort = port
    }
  }

  // Watched, because every monitor's widget holds its own copy: without the
  // re-read, a profile saved on one screen is written over the next time
  // another screen saves anything, even just a fold.
  FileView {
    id: stateFile
    path: root.statePath
    printErrors: false
    watchChanges: true
    atomicWrites: true
    onFileChanged: reload()
    onLoaded: root.applyState(text())
    // Only a first read may fall back to defaults. After that, a file that's
    // gone keeps what's in memory, and the next save puts it back.
    onLoadFailed: if (!root.stateLoaded) root.applyState("{}")
  }

  FileView {
    id: stateBadFile
    path: root.statePath + ".unreadable"
    printErrors: false
    atomicWrites: true
  }

  // Proton's file, not ours. Watched rather than polled, because the CLI
  // rewrites it on every `config set` and the panel would otherwise show a
  // stale copy of a file that just changed underneath it.
  FileView {
    id: protonFile
    path: root.protonSettingsPath
    printErrors: false
    watchChanges: true
    atomicWrites: true
    onLoaded: { root.protonFileMissing = false; root.readProtonSettings(text()) }
    onFileChanged: reload()
    // No file yet, or no permission to read it. Either way there is nothing
    // to edit and the panel says so instead of offering a switch that would
    // have to create it.
    onLoadFailed: { root.protonFileMissing = true; root.protonSettings = null; root.splitLoaded = true }
    onSaveFailed: root.splitError = "Could not save Proton's settings"
  }

  Timer {
    id: watchTimer
    interval: root.watchIntervalSec * 1000
    repeat: true
    running: root.installed
    triggeredOnStart: true
    onTriggered: {
      root.watchLink()
      if (root.protonFileMissing) protonFile.reload()
    }
  }

  Timer {
    id: statusTimer
    // Only while the panel is open, because everything `protonvpn status`
    // feeds (the location, the detail rows, "Connecting…") is only shown
    // there. The bar icon runs on nmcli, and a tunnel that comes or goes
    // behind our back gets one refresh from the link watcher.
    //
    // Every run is a fresh Python process that opens a new Secret Service
    // connection, because the CLI probes the keyring on every start. A poll
    // with the panel closed showed nothing and fed gnome-keyring thousands
    // of short-lived clients a day, enough to trip a race that aborts the
    // daemon (#63).
    interval: 5000
    repeat: true
    // Not while a connect or disconnect is running: `protonvpn connect`
    // blocks for 30-60s, and a 5s poll across that is where most of the
    // concurrent CLI processes used to come from. delayedRefresh pulls fresh
    // state 1.2s after the action finishes, so nothing is lost by waiting.
    running: root.panelOpen && root.installed && root.signedIn && !root.busy
    onTriggered: root.refreshStatus()
  }

  Timer {
    id: delayedRefresh
    interval: 1200
    repeat: false
    onTriggered: {
      root.watchLink()
      root.refreshStatus()
    }
  }

  // Start exactly one deferred probe, the moment a slot frees up, so the queue
  // drains at the CLI's own pace rather than waiting on a timer tick.
  // Account first: `signedIn` gates the map, the tabs and every setting.
  function drainProbes() {
    if (cliBusy) return
    if (_wantAccount) { _wantAccount = false; refreshAccount(); return }
    if (_wantConfig) { _wantConfig = false; loadConfig(); return }
    if (_wantCountries) { _wantCountries = false; loadCountries(false); return }
    if (_wantStatus) { _wantStatus = false; refreshStatus(); return }
  }

  // Safety net only: drainProbes() normally runs from each probe's exit.
  Timer {
    id: probeRetry
    interval: 600
    repeat: true
    running: root._probesPending && root.installed
    onTriggered: root.drainProbes()
  }

  Timer {
    id: accountRetry
    interval: 5000
    repeat: false
    onTriggered: root.refreshAccount()
  }

  Timer {
    id: actionStatusTimer
    interval: 6000
    repeat: false
    onTriggered: root.actionStatus = ""
  }

  // Sign-in happens out of process in a terminal; poll for a while so the
  // panel flips to the signed-in view on its own.
  Timer {
    id: signInWatch
    interval: 3000
    repeat: true
    triggeredOnStart: false
    property int ticks: 0
    onRunningChanged: if (running) ticks = 0
    onTriggered: {
      ticks += 1
      root.refreshAccount()
      if (root.signedIn || ticks > 40) stop()
    }
  }

  // Same idea for the package install: up to five minutes for pacman.
  Timer {
    id: installWatch
    interval: 3000
    repeat: true
    property int ticks: 0
    onRunningChanged: if (running) ticks = 0
    onTriggered: {
      ticks += 1
      root.probeInstalled()
      if (root.installed || ticks > 100) {
        stop()
        root.installing = false
      }
    }
  }

  Process {
    id: whichProcess
    running: false
    command: []
    onExited: function(exitCode) {
      var was = root.installed
      root.installed = exitCode === 0
      if (root.installed) {
        if (!was) {
          root.installing = false
          root.lastError = ""
          root.statusText = "Checking…"
        }
        root.refresh()
        root.loadCities(false)
      } else if (!root.installing) {
        root.statusText = "Proton VPN CLI not installed"
      }
    }
  }

  Process {
    id: pacmanProcess
    running: false
    command: []
    onExited: function(exitCode) { root.gtkAppInstalled = exitCode === 0 }
  }

  Process {
    id: watchProcess
    running: false
    command: []
    stdout: StdioCollector { id: watchStdout; waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) {
        root._watchFailures++
        // Three misses in a row: stop showing the last answer as current.
        // The tunnel state now comes from the CLI alone, asked once here.
        // Its last answer is dropped too: it may be older than the last drop
        // nmcli saw, so until a fresh run answers the panel says unknown.
        if (root._watchFailures === 3) {
          root.linkActive = false
          root.linkServer = ""
          root.linkDevice = ""
          root.statusConnected = false
          root.statusConnecting = false
          root.statusKnown = false
          root._linkGen++
          root.refreshStatus()
        } else if (root._watchFailures > 3 && root._watchFailures % 3 === 0) {
          // Still no nmcli, so the CLI is the only source: ask it again
          // every third poll rather than let its last answer go stale.
          root.refreshStatus()
        }
        return
      }
      var recovered = !root.linkKnown
      root._watchFailures = 0
      var link = Model.parseActiveVpn(String(watchStdout.text || ""))
      var was = root.linkActive
      if (link.active !== was || recovered) root._linkGen++
      root.linkActive = link.active
      root.linkServer = link.server
      root.linkDevice = link.device
      if (link.active && !was) root.trafficReset()
      if (!link.active && was) root.trafficReset()
      // A tunnel we didn't ask to close is the one thing a person must hear
      // about: the icon dimming is not a signal most people read.
      //
      // A connect in flight is not that. Two things take the tunnel down
      // mid-connect and neither is news: switching servers tears the old one
      // down first, and every `protonvpn connect` briefly double-activates,
      // because the CLI adds the NM profile (which NetworkManager then
      // auto-activates on its own, autoconnect defaults to yes) and then
      // explicitly activates it, so NM preempts its own activation. Without
      // this guard that lands as "You're no longer protected" in the middle
      // of a connect the person just asked for.
      if (was && !link.active) {
        // nmcli just watched the tunnel go. The status run below normally
        // agrees a second later, but with no background poll to catch a
        // failed one, a stale "connected" from the last run would keep the
        // bar claiming Protected over no tunnel. The link is the fresher
        // fact, and the next good status run corrects this either way.
        root.statusConnected = false
        if (!root._expectDown && !actionProcess.running && !connectProcess.running)
          root.notify("VPN Disconnected \udb83\udfc6", "You're no longer protected.", "critical")
        root._expectDown = false
      }
      root.reconcile()
      root.autoReconcile()
      // The tunnel came up or went away behind our back (CLI in a terminal,
      // a drop, a reconnect), pull the detail rows back in sync.
      if (was !== link.active || recovered) root.refreshStatus()
      // A tunnel we didn't think we were signed in for means the account
      // state is wrong, not the link. Re-probe rather than trusting it.
      // Not while a retry is already scheduled, or a CLI that can't answer
      // gets spawned on every 4 s poll on top of the retry's own schedule.
      if (link.active && !root.signedIn && !accountRetry.running) root.refreshAccount()
    }
  }

  Process {
    id: statusProcess
    running: false
    command: []
    stdout: StdioCollector { id: statusStdout; waitForEnd: true }
    stderr: StdioCollector { id: statusStderr; waitForEnd: true }
    // `protonvpn status` sometimes prints its whole answer and then dies on
    // the way out: a worker thread in Proton's native extension is still
    // running while the interpreter is being torn down, and the process ends
    // on a signal after everything was written and flushed. That reaches
    // here as a crash exit with the signal number for a code. A crash after
    // a complete Status line is a crash of the exit path, not of the answer,
    // so the answer is kept. A normal non-zero exit is still the CLI saying
    // it failed, and an unfinished line, a traceback or no output at all is
    // still an error whatever ended the process.
    onExited: function(exitCode, exitStatus) {
      root._probeRunning = false
      // Another monitor's widget has the CLI. Keep what we know and ask again.
      if (root.lockBusy(exitCode)) root._wantStatus = true
      Qt.callLater(root.drainProbes)
      if (root.lockBusy(exitCode)) return
      // Started before nmcli last saw the tunnel go up or down, so it
      // describes the tunnel as it was. Applying it could put a dropped
      // tunnel back on the badge and hold off Always On. Ask again instead.
      if (root._statusGen !== root._linkGen) {
        root._wantStatus = true
        return
      }
      var out = String(statusStdout.text || "")
      // A stall after the whole answer was printed is the same exit-path
      // failure as the crash, just slower, and `timeout` ended it for us.
      // flock reports a child killed by a signal as a normal exit of 128 plus
      // the signal, so the crash arrives here as a code, not as exitStatus.
      var crashed = exitStatus !== 0 || exitCode > 128 || root.probeStalled(exitCode)
      if (exitCode === 0 || (crashed && Model.statusComplete(out))) {
        root.applyStatus(out)
        root.lastError = ""
      } else {
        // No answer is not "still connected". Drop the old one, so the badge
        // follows nmcli alone, or reads unknown if nmcli is not answering.
        root.statusConnected = false
        root.statusConnecting = false
        root.statusKnown = false
        root.lastError = Model.elide(String(statusStderr.text || "") || "protonvpn status failed")
      }
    }
  }

  Process {
    id: accountProcess
    running: false
    command: []
    stdout: StdioCollector { id: accountStdout; waitForEnd: true }
    stderr: StdioCollector { id: accountStderr; waitForEnd: true }
    onExited: function(exitCode) {
      root._probeRunning = false
      Qt.callLater(root.drainProbes)
      // Waiting on another monitor's widget is not the CLI failing, so it
      // doesn't count toward giving up.
      if (root.lockBusy(exitCode)) {
        accountRetry.interval = 5000
        accountRetry.restart()
        return
      }
      // A one-off failure must not latch "signed out" forever, retry instead
      // of leaving a signed-in user staring at a sign-in prompt. Only after
      // several in a row does the panel give up waiting, see accountGiveUpAfter.
      if (exitCode !== 0) {
        root._accountFailures += 1
        if (root._accountFailures >= root.accountGiveUpAfter) {
          root.accountProbed = true
          root.signedIn = false
          root.lastError = root.probeStalled(exitCode)
            ? "Proton VPN isn't answering. Is your keyring unlocked?"
            : Model.elide(String(accountStderr.text || "") || "protonvpn info failed")
        }
        accountRetry.interval = root._accountFailures >= root.accountGiveUpAfter ? 60000 : 5000
        accountRetry.restart()
        return
      }
      if (root._accountFailures >= root.accountGiveUpAfter) root.lastError = ""
      root._accountFailures = 0
      var info = Model.parseAccount(String(accountStdout.text || ""))
      var was = root.signedIn
      root.accountProbed = true
      root.signedIn = info.signedIn
      root.account = info.account
      root.plan = info.plan
      if (info.signedIn && !was) {
        root.loadCountries(true)
        root.loadConfig()
        // Signing in fetches the account's tier into the cache.
        root.loadCities(true)
      }
      if (!info.signedIn) {
        // The CLI answered and says signed out. With a tunnel up, the link
        // watcher would otherwise ask again on every poll, one CLI start
        // and one keyring client every few seconds for as long as it lasts.
        if (root.linkActive) {
          accountRetry.interval = 60000
          accountRetry.restart()
        }
        root.maxTier = -1
        root.countries = []
        root.countriesLoaded = false
        root.config = {}
        root.configLoaded = false
      }
    }
  }

  Process {
    id: configProcess
    running: false
    command: []
    stdout: StdioCollector { id: configStdout; waitForEnd: true }
    onExited: function(exitCode) {
      root._probeRunning = false
      // Still settling: the re-read that clears configPending is only queued.
      if (root.lockBusy(exitCode)) {
        root._wantConfig = true
        Qt.callLater(root.drainProbes)
        return
      }
      root.configPending = ""
      root.configPendingValue = ""
      Qt.callLater(root.drainProbes)
      if (exitCode !== 0) return
      root.config = Model.parseConfig(String(configStdout.text || ""))
      root.configLoaded = true
    }
  }

  Process {
    id: setConfigProcess
    running: false
    command: []
    stdout: StdioCollector { id: setConfigStdout; waitForEnd: true }
    stderr: StdioCollector { id: setConfigStderr; waitForEnd: true }
    onExited: function(exitCode) {
      var err = String(setConfigStderr.text || "") || String(setConfigStdout.text || "")
      var key = root._configKey
      var value = root._configValue
      root._configKey = ""
      root._configValue = ""
      if (exitCode !== 0) {
        if (key === "netshield" && value === "malware-ads-trackers" && Model.isPlanError(err)) {
          root.applyConfig("netshield", "malware-only")
          return
        }
        if (root.lockBusy(exitCode)) root.lastError = "Proton VPN is busy, try again in a moment"
        else root.lastError = Model.isPlanError(err) ? "Requires a Proton VPN Plus plan" : Model.elide(err || "Setting failed")
      }
      // Last step of a kill switch change: whatever the CLI made of it, the
      // tunnel goes back up. Before loadConfig(), so the re-read queues behind
      // the connect instead of racing it.
      if (root._ksCycle) root.ksCycleFinish()
      root.loadConfig()
    }
  }

  Process {
    id: serversProcess
    running: false
    command: []
    stdout: StdioCollector { id: serversStdout; waitForEnd: true }
    onExited: function(exitCode) {
      root.serversLoading = false
      if (exitCode !== 0) { root.servers = []; return }
      try {
        root.servers = JSON.parse(String(serversStdout.text || "[]"))
      } catch (e) {
        root.servers = []
      }
    }
  }

  Process {
    id: citiesProcess
    running: false
    command: []
    stdout: StdioCollector { id: citiesStdout; waitForEnd: true }
    onExited: function(exitCode) {
      if (exitCode !== 0) return
      try {
        var out = JSON.parse(String(citiesStdout.text || "{}"))
        var list = out ? out.cities : null
        root.cities = Array.isArray(list) ? list : []
        // Only a real tier moves this: a missing cache says nothing about
        // the account, and must not flip the panel between plans.
        if (out && typeof out.maxTier === "number" && out.maxTier >= 0) root.maxTier = out.maxTier
        root.citiesLoaded = root.cities.length > 0
      } catch (e) {
        root.cities = []
        root.citiesLoaded = false
      }
    }
  }

  Process {
    id: locateProcess
    running: false
    command: []
    stdout: StdioCollector { id: locateStdout; waitForEnd: true }
    onExited: function(exitCode) {
      try {
        var place = exitCode === 0 ? JSON.parse(String(locateStdout.text || "{}")) : {}
        root.currentPlace = place && place.lat !== undefined && place.lat !== null ? place : null
      } catch (e) {
        root.currentPlace = null
      }
      if (root._locatePending !== "") {
        var next = root._locatePending
        root._locatePending = ""
        root.locateServer(next)
        return
      }
      // A place with no address: a server with several entry machines,
      // looked up before the client had recorded which one it chose. Look
      // once more when it has had time to, and only once per server.
      var p = root.currentPlace
      if (p && !p.ip && root._relocated !== p.name) {
        root._relocated = p.name
        locateAgain.restart()
      }
    }
  }

  Timer {
    id: locateAgain
    interval: 10000
    onTriggered: {
      var p = root.currentPlace
      if (!p || p.ip || p.name !== root.displayServer || !root.linkActive || locateProcess.running) return
      locateProcess.command = ["python3", root.scriptPath, "--locate", p.name]
      locateProcess.running = true
    }
  }

  Process {
    id: countriesProcess
    running: false
    command: []
    stdout: StdioCollector { id: countriesStdout; waitForEnd: true }
    onExited: function(exitCode) {
      root._probeRunning = false
      if (root.lockBusy(exitCode)) root._wantCountries = true
      Qt.callLater(root.drainProbes)
      if (exitCode !== 0) return
      var list = Model.parseCountries(String(countriesStdout.text || ""))
      root.countries = list
      root.countriesLoaded = list.length > 0
    }
  }

  // The watchdog behind the limits in actionCommand(). It only fires if those
  // didn't end the process: it drops the optimistic state first, so nothing
  // waits on the exit, then sends SIGTERM, and SIGKILL ten seconds later.
  property bool _watchdogFired: false
  property string _actionName: ""
  property int watchdogMs: (actionLockWaitSec + actionTimeoutSec + 15) * 1000
  Connections {
    target: root
    function onBusyChanged() {
      watchdogKill.stop()
      if (root.busy) { root._watchdogFired = false; actionWatchdog.restart() }
      else actionWatchdog.stop()
    }
  }
  Timer {
    id: actionWatchdog
    interval: root.watchdogMs
    onTriggered: {
      var connecting = connectProcess.running
      root._watchdogFired = true
      root._desired = -1
      root._expectDown = false
      root._target = null
      root.pendingLabel = ""
      if (connecting) root.activeProfile = ""
      root.lastError = (connecting ? "Connect" : root._actionName) + " timed out"
      root.actionStatus = root.lastError
      if (connecting) connectProcess.signal(15)
      else actionProcess.signal(15)
      watchdogKill.restart()
      root.watchLink()
    }
  }
  Timer {
    id: watchdogKill
    interval: 10000
    onTriggered: {
      if (connectProcess.running) connectProcess.signal(9)
      if (actionProcess.running) actionProcess.signal(9)
    }
  }

  Process {
    id: connectProcess
    running: false
    command: []
    stdout: StdioCollector { id: connectStdout; waitForEnd: true }
    stderr: StdioCollector { id: connectStderr; waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      root._actionEndedMs = Date.now()
      var out = String(connectStdout.text || "")
      var err = String(connectStderr.text || "")
      var target = root._target
      var wasAuto = root._autoAttempt
      root._target = null
      root._autoAttempt = false
      root.pendingLabel = ""
      // An Always On reconnect that found the CLI taken, most likely by the
      // same reconnect from another monitor. Not a failure: nothing is
      // marked, nothing is said, and the next link poll looks again.
      if (wasAuto && root.lockBusy(exitCode) && !root._watchdogFired) {
        root._desired = -1
        root.actionStatus = ""
        return
      }
      // Exit 0 is not proof of a tunnel. The CLI also exits 0 when it
      // refuses to run beside the Proton desktop app, when it declines a
      // server above the account's plan, and for a help flag. Only its own
      // "Connected to ..." line counts; without it nothing is announced,
      // nothing is recorded, and the override is dropped so the panel shows
      // what the link actually is.
      var ok = exitCode === 0 && exitStatus === 0 && !root._watchdogFired && Model.connectedLine(out) !== ""
      root._autoNextMs = wasAuto && !ok ? Date.now() + root.autoRetryMs : 0
      if (ok) root._autoPinFailed = false
      else if (wasAuto) root._autoPinFailed = true
      if (!ok) {
        root._desired = -1
        root.activeProfile = ""
        var text = root.actionLimitText(exitCode, exitStatus, "Connect") || err || out || "Connect failed"
        if (!Model.isPlanError(text)) root.lastError = Model.elide(text)
        else if (root.freePlan) root.lastError = "Needs Proton VPN Plus. Fastest picks a Free server for you."
        else root.lastError = "Requires a Proton VPN Plus plan"
        root.actionStatus = root.lastError
        actionStatusTimer.restart()
      } else {
        root.lastError = ""
        // The confirmation line, which is not always the first one: an expired
        // server list puts "Server list is outdated, updating..." ahead of it,
        // and that is not what the panel or the notification should report.
        var line = Model.elide(Model.connectedLine(out), 90)
        root.actionStatus = line
        actionStatusTimer.restart()
        // Fastest, Random, P2P, Secure Core and Tor arrive here with no target
        // because you didn't name a destination, but you still ended up
        // somewhere. Recover it from the CLI's own confirmation line so Recent
        // is a record of where you've been, not only of what you clicked.
        // Not on Free: the CLI won't connect to a server by name there, so a
        // Recent row for it would be a button that can only fail.
        if (!target && !root.freePlan) {
          var landed = Model.parseConnected(out)
          if (landed) target = {
            key: "server:" + landed.name,
            title: landed.city !== "" ? landed.city : landed.name,
            subtitle: [landed.country, landed.name].filter(function(v) { return v !== "" }).join(" · "),
            args: [landed.name]
          }
        }
        root.recordRecent(target)
        // "Connected to NL#42 in Amsterdam, Netherlands." -> the server, plus
        // the protocol the CLI is configured for, since its confirmation
        // line never names it and `protonvpn status` hasn't run yet.
        var where = line.replace(/^connected to\s+/i, "").replace(/\.\s*$/, "")
        var proto = Model.protocolLabel(root.protonSettings ? root.protonSettings["protocol"] : "")
        root.notify("VPN Connected \udb80\udf3e", [where, proto].filter(function(v) { return v !== "" }).join(" · "), "normal")
        root.loadCities(true)
      }
      // Look at the link now rather than waiting up to watchIntervalSec, so
      // the override is released against fresh data as soon as possible.
      root.watchLink()
      delayedRefresh.restart()
    }
  }

  Process {
    id: actionProcess
    running: false
    command: []
    stdout: StdioCollector { id: actionStdout; waitForEnd: true }
    stderr: StdioCollector { id: actionStderr; waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      root._actionEndedMs = Date.now()
      var out = String(actionStdout.text || "")
      var err = String(actionStderr.text || "")
      root.pendingLabel = ""
      // An action the watchdog ended failed, whatever code it left with.
      var failed = exitCode !== 0 || exitStatus !== 0 || root._watchdogFired
      if (failed) {
        root._desired = -1
        root._expectDown = false
        root.lastError = Model.elide(root.actionLimitText(exitCode, exitStatus, root._actionName) || err || out || "Command failed")
        root.actionStatus = root.lastError
        actionStatusTimer.restart()
      } else {
        root.lastError = ""
        root.actionStatus = ""
      }
      // Second step of a kill switch change: the tunnel is down, which is the
      // only state the CLI will accept the setting in. A failed disconnect
      // means the tunnel is still up, so there is nothing to try and the row
      // goes back to what the CLI last reported.
      if (root._ksCycle) {
        if (failed) {
          root._ksCycle = false
          root._ksReturn = null
          root.configPending = ""
          root.configPendingValue = ""
        } else {
          root.applyConfig("kill-switch", root._ksValue)
        }
      }

      root.watchLink()
      root.refreshAccount()
      delayedRefresh.restart()
    }
  }
}
