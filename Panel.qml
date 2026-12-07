import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root
  moduleName: "petealeon.router"
  ipcTarget: "petealeon.router"
  manageIpc: false

  property var anchorItem: null
  property bool openedFromHotkey: false
  property var hostWidget: null
  readonly property var barIdentity: hostWidget || root

  // KeyboardPanel owns the popup window, keyboard-focus priming, outside-click
  // dismissal, popout coordination and the bar-strip mask, but it only offers
  // `centerOnBar` (screen centre) versus icon-centred placement, and its
  // `cardOrigin` is readonly. Neither KeyboardPanel nor PopupCard exposes a
  // section/corner mode, so a card flush with the bar section's screen corner
  // cannot be asked for through the public API. Its card is reachable from
  // content this plugin owns (content -> contentHolder -> card), so the two
  // Bindings below take over x/y only and every other behaviour is inherited.
  readonly property var card: {
    var holder = keyCatcher ? keyCatcher.parent : null
    var candidate = holder ? holder.parent : null
    // BorderSurface is the only ancestor exposing contentTopInset. Requiring
    // it keeps the override from latching onto an unrelated item should the
    // shell restructure its content hierarchy; when it does not resolve, the
    // bindings disable and KeyboardPanel's own positioning stands.
    return candidate && candidate.contentTopInset !== undefined ? candidate : null
  }

  // Top-left of the card in screen coordinates, replacing cardOrigin.
  // Perpendicular axis (away from the bar) keeps KeyboardPanel's rule: the
  // bar occupies that edge, so the card sits a `gap` clear of it. Use
  // panel.barThickness (the strip thickness) rather than the full bar window
  // size, since Omarchy 4.5 spans the window across the whole screen.
  // Parallel axis (along the bar) is flush with the screen end nearest the
  // icon, so a widget sitting at the end of its section opens in that
  // section's corner rather than wherever the icon happens to be. Inside the
  // deadzone the shell's icon-centred placement is kept, which is the right
  // reading for a centre-section widget where "flush" has no meaningful answer.
  //
  // Everything read here is reactive: anchorScreenPos is a shell binding fed by
  // a TransformWatcher, so dragging the entry to another section re-derives
  // the flush end with no extra wiring here.
  function cardOrigin() {
    var w = panel.contentWidth
    var h = panel.contentHeight
    var sw = panel.screenW
    var sh = panel.screenH
    var m = panel.margin
    var gap = panel.gap
    var pos = panel.barPos
    var verticalBar = pos === "left" || pos === "right"
    var thickness = panel.barThickness !== undefined
      ? panel.barThickness
      : (verticalBar ? (panel.barW || 0) : (panel.barH || 0))
    var x = 0
    var y = 0

    if (pos === "top") y = thickness + gap
    else if (pos === "bottom") y = sh - thickness - h - gap
    else if (pos === "left") x = thickness + gap
    else x = sw - thickness - w - gap

    var extent = verticalBar ? sh : sw
    var centre = verticalBar
      ? panel.anchorScreenPos.y + panel.anchorH / 2
      : panel.anchorScreenPos.x + panel.anchorW / 2
    var half = extent / 2
    var deadzone = extent * 0.12

    if (centre > half + deadzone) {
      if (verticalBar) y = sh - h - m
      else x = sw - w - m
    } else if (centre < half - deadzone) {
      if (verticalBar) y = m
      else x = m
    } else if (verticalBar) {
      y = panel.anchorScreenPos.y + panel.anchorH / 2 - h / 2
    } else {
      x = panel.anchorScreenPos.x + panel.anchorW / 2 - w / 2
    }

    x = Math.max(m, Math.min(x, sw - w - m))
    y = Math.max(m, Math.min(y, sh - h - m))
    return Qt.point(Math.round(x), Math.round(y))
  }

  Binding {
    target: root.card
    property: "x"
    value: root.cardOrigin().x
    when: root.card !== null
    restoreMode: Binding.RestoreBindingOrValue
  }

  Binding {
    target: root.card
    property: "y"
    value: root.cardOrigin().y
    when: root.card !== null
    restoreMode: Binding.RestoreBindingOrValue
  }

  function open() {
    openedFromHotkey = false
    setCenterHoverRevealSuppressed(false)
    root.controller.show()
  }

  function openFromHotkey() {
    openedFromHotkey = true
    root.controller.show()
    Qt.callLater(function() {
      if (root.opened) setCenterHoverRevealSuppressed(true)
    })
  }

  function close() {
    setCenterHoverRevealSuppressed(false)
    root.controller.hide()
  }

  function toggle() {
    if (root.opened) root.close()
    else root.open()
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.barIdentity, direction)
    return false
  }

  function setCenterHoverRevealSuppressed(value) {
    if (root.bar && typeof root.bar.setCenterHoverRevealSuppressed === "function") {
      root.bar.setCenterHoverRevealSuppressed(value)
      return
    }
    if (root.bar && "centerHoverRevealSuppressed" in root.bar)
      root.bar.centerHoverRevealSuppressed = value
  }

  readonly property string label: "\uF0C1"
  readonly property string tooltipLabel: "Audio routes"

  // ------------------------------------------------------------------ state

  property var sinks: []
  property var sinkInputs: []
  property var clients: []
  property var rules: []
  // Best known name per sink, including sinks pactl no longer reports (see
  // Model.friendlySinkName for the last-resort formatting).
  property var sinkLabels: ({})
  // {stale sink name: live sink name} for rule targets that are really the same
  // device under a different bluetooth profile index. The helper follows the
  // device by MAC, so the app stays routed; the panel uses this to avoid also
  // drawing a disconnected ghost row for the profile the rule happens to name.
  property var sinkAliases: ({})
  property var pendingWrites: []
  property string defaultSinkName: ""
  property string stateSignature: ""
  property bool stateLoaded: false
  // Set when the helper's `list` read of pactl is degraded (missing sinks or
  // streams). Surfaced as a small amber note under the header — the panel
  // cannot route while pactl is unreadable, and saying so beats silence.
  property string stateError: ""

  property var appRows: []
  property var outputRows: []
  property int pinnedCount: 0
  property string _appRowsSig: ""
  property string _outRowsSig: ""

  // ------------------------------------------------------------------ state

  property color accent: Commons.Color.accent
  readonly property color textColor: root.bar ? root.bar.foreground : Commons.Color.popups.text

  // Effective watcher state as seen by the header's on/off switch: `on` only
  // when the watcher is both enabled by intent and actually alive. A watcher
  // that died (crash budget exhausted) therefore reads as off, and toggling it
  // back on resets the budget.
  readonly property bool routingOn: root.hostWidget ? (root.hostWidget.watchEnabled && root.hostWidget.watchAlive) : false
  readonly property string toggleHint: root.routingOn ? "Turn routing off" : "Turn routing on"
  // Proxied from the host widget, which owns the revert: non-empty when moving
  // streams back to the default sink did not fully take. Routing can be off
  // (watcher stopped, switch showing off) while this is set, which is the
  // combination that used to be reported as a clean success.
  readonly property string restoreError: root.hostWidget ? String(root.hostWidget.restoreError || "") : ""

  // Omarchy theme roles: accent = "your routes" highlight, foreground =
  // system routes (neutral). Both re-evaluate live when the theme swaps.
  readonly property color userRouteColor: Commons.Color.accent
  readonly property color standardRouteColor: Commons.Color.foreground

  // Row highlight fills for the patchbay grid, derived from the theme's accent
  // (not literally "accent" the property, which is a string): a wash of the
  // routing color reads as "this row is live" on both dark and light themes.
  // Hover/cursor and armed-selection are two tiers so a clicked-but-not-dragged
  // source stays visibly selected without looking identical to a sleeping row.
  // borderSpec is resolved per-state by ThemeSurface/BorderSurface; for the
  // plain rounded Rectangle here, the selected border is an accent hairline.
  readonly property color rowHoverFill: root.bar
    ? Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, 0.22)
    : "transparent"
  readonly property color rowSelectedFill: root.bar
    ? Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, 0.38)
    : "transparent"
  readonly property color rowSelectedBorder: root.bar
    ? Qt.rgba(Commons.Color.accent.r, Commons.Color.accent.g, Commons.Color.accent.b, 0.8)
    : "transparent"

  function lineColor(style) {
    if (style === "pinned" || style === "ghost" || style === "pending" || style === "stored") return root.userRouteColor
    return root.standardRouteColor
  }
  readonly property int rowH: Style.space(32)
  readonly property int rowGap: Style.space(4)
  readonly property int rowStep: root.rowH + root.rowGap
  readonly property int minLabelW: Style.space(80)
  readonly property int appDotX: Style.space(12)
  readonly property int outDotX: Style.space(48)
  readonly property int connectorLever: Style.space(30)
  // The source circle sits immediately after its name rather than at the far
  // right of the column, so the label needs no right-hand gutter reserved for
  // it. That reclaimed width is what pays for the wider output column below.
  // The circle is 6px with a 13px ring around it, so a dot at the very end of
  // the name still needs ring/2 plus a pad clear of the column edge.
  readonly property int dotGap: Style.space(8)
  readonly property int dotRightPad: Style.space(6)
  readonly property real dotRingR: 6.5
  // Widest a source label may grow before it ellipsizes: the app column less the
  // fixed left inset, the gap, the ring's right half and the edge pad. About 19
  // characters at the default monospace 12px.
  readonly property int appLabelMaxW: Math.max(
    root.minLabelW,
    appCol.width - (root.appDotX + root.labelPad) - root.dotGap - root.dotRingR - root.dotRightPad
  )
  // Output labels wrap to two lines instead of ellipsizing, because the tail of
  // an output name carries the part that matters ("Analog Stereo" says what the
  // port is) and an ellipsis eats exactly that. 210px of column leaves ~20
  // characters a line, so 40 in all: the longest name seen on this machine,
  // "ThinkPad Dock USB Audio Analog Stereo", fits without truncation.
  readonly property int outColW: Style.space(210)
  // The patch grid shares one row height across both columns. Earlier builds
  // sized the app column from the theme's popup-row-height token (28px) and the
  // output rows at 32px, so the two dot lanes diverged by 4px per row and a
  // source routed to the output beside it sloped downhill instead of running
  // level. Output names wrap to two lines, which sets the floor: 32px fits two
  // ~14px lines while 28px would clip the second one. outRowH is derived from
  // root.rowH rather than restated so the two can never drift apart again.
  readonly property int outRowH: root.rowH
  readonly property int outRowStep: root.outRowH + root.rowGap
  // Pad left of every source label. It once held the "is outputting" speaker
  // glyph; the glyph is gone (the row's own circle already signals playback), but
  // the pad stays so labels line up in one column and the shortcut keycap has a
  // clear slot beside them.
  readonly property int labelPad: Style.space(18)

  // Where each row put its circle, published by the delegate that draws it. The
  // patch lines, the ring's click target and the drag ghost all read it back
  // instead of recomputing the position, so they cannot disagree with the dot
  // they are meant to touch. Mutated in place, which is fine: every reader is an
  // event handler (paint, press, drag), not a binding.
  property var _dotX: ({})

  function noteDotX(key, x) {
    if (key === "") return
    root._dotX[key] = x
  }

  function clearDotX(key) {
    delete root._dotX[key]
  }

  // The vertical counterpart of _dotX, for the output column. Same contract: the
  // delegate that draws the dot publishes its centre, and everything that has to
  // land on that dot reads it back. The agreement is not cosmetic here, it is
  // load-bearing: the patch canvas draws its line endpoint behind the columns
  // (canvas z:1, columns z:2), so when the passive dot and the endpoint dot
  // coincide the passive one hides the endpoint and the row shows a single dot.
  // Let them drift apart and a connected output grows a second dot in the gap
  // between them, which is exactly what a half-correct anchor produces.
  //
  // Unlike _dotX this repaints the canvas on every write. The map is mutated in
  // place, so the Canvas's dependency on root._outDotY never fires on its own;
  // a label that re-wraps (theme or font-scale change, an output coming back
  // online) would otherwise leave the line pointing at the old position.
  property var _outDotY: ({})

  property bool _repaintQueued: false

  // Repaint the patch canvas, guarding the one case where it cannot be done
  // yet. linkCanvas is declared after the columns, so it does not exist while the
  // first row's delegate is reporting in, and an unguarded requestPaint() there
  // throws a TypeError once per row. Coalescing matters for the same reason: a
  // dozen rows reporting in the same frame want one repaint between them, not a
  // dozen, and callLater lands after the layout pass so a label that has just
  // re-wrapped is repainted at its new position rather than its old one.
  function repaintPatch() {
    if (!root.linkCanvas) return
    if (root._repaintQueued) return
    root._repaintQueued = true
    Qt.callLater(function() {
      root._repaintQueued = false
      if (root.linkCanvas) root.linkCanvas.requestPaint()
    })
  }

  function noteOutDotY(key, y) {
    if (key === "") return
    root._outDotY[key] = y
    root.repaintPatch()
  }

  function clearOutDotY(key) {
    delete root._outDotY[key]
    root.repaintPatch()
  }

  // The y of an output row's dot centre, in that row's own coordinates. A row
  // whose delegate has not reported yet falls back to the row centre, which is
  // where the dot sat before labels could wrap onto a second line.
  function outDotCenterY(row) {
    if (!row) return root.outRowH * 0.5
    var known = root._outDotY[row.key]
    if (known !== undefined) return known
    return root.outRowH * 0.5
  }

  // The x of a source row's circle centre: the end of its name, plus the gap.
  // A row whose delegate has not reported yet falls back to the shortest
  // possible name, which is the leftmost the dot can ever sit.
  function appDotXFor(row) {
    if (!row) return root.appDotX
    var known = root._dotX[row.key]
    if (known !== undefined) return known
    return root.appDotXForWidth(0)
  }

  function appDotXForWidth(advanceWidth) {
    return root.appDotX + root.labelPad
      + Math.min(advanceWidth, root.appLabelMaxW)
      + root.dotGap
  }

  // The audio stack and our own tooling are not routable. The list and the
  // predicate live in Model.js and there only: this property used to hold a
  // second copy of the names, and the two drifted without the selftest noticing
  // because it compared the name lists and not the rule applied to a name.
  // See Model.isExcludedClient.

  readonly property bool busy: root.dragging

  // interaction
  property string dragKey: ""
  property int dragRowIndex: -1
  property string selectKey: ""
  property bool dragging: false
  property real ghostX: 0
  property real ghostY: 0
  property string hoverAppKey: ""
  property string hoverTarget: ""

  // Keyboard cursor. appCol and outCol share one row grid: both columns' rows
  // are root.outRowH tall, so row i of each column starts at the same y and the
  // source circle and output dot of a same-level pair sit on the same line.
  // cursorRow is still an index into whichever grid the cursor is in, and
  // anything that maps a row to a y has to ask which column it refers to, but
  // the two columns no longer resize independently.
  // "header" is a virtual section above row 0 holding the routing switch.
  // The cursor is keyed rather than purely indexed because rows come and go
  // under it: buildRows() re-sorts appRows whenever a stream appears, stops
  // or changes device, and the 1s refresh timer runs that even while the user
  // is navigating.
  property bool cursorActive: false
  property string cursorSection: "header"
  property int cursorRow: 0
  property string appCursorKey: ""
  property string outCursorKey: ""

  // Shortcut badges. Every row gets a single meaning to one key, so the badge
  // always shows exactly what pressing it does. Sources take letters first, in
  // row order; outputs 1-9 take digits; outputs 10+ take whatever letters the
  // sources left over. j/k/h/l/x never reach onTextKey (the shell's key
  // catcher owns them for movement and delete), and r is reserved for the
  // routing on/off toggle, so none of those may be handed out as a badge.
  readonly property string reservedShortcuts: "jkhlxr"
  property var shortcutLetters: []
  property var shortcutTail: []
  readonly property bool headerHasCursor: root.cursorActive && root.cursorSection === "header"
  readonly property int cursorRowCount: Math.max(root.appRows.length, root.outputRows.length)
  property var _clientCount: ({})
  property bool _hadInputs: false
  property int _emptyStreak: 0

  property var lineSpecs: []
  property var ghostFrom: null

  function helperPath() {
    var url = String(Qt.resolvedUrl("assets/omarchy-router"))
    return url.indexOf("file://") === 0 ? url.substring(7) : url
  }

  Process {
    id: stateProc
    command: ["python3", root.helperPath(), "list"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyState(text)
    }
  }

  Timer {
    id: refreshTimer
    interval: 1000
    repeat: true
    running: root.opened && !root.busy
    onTriggered: root.requestState()
  }

  onOpenedChanged: {
    if (root.opened) {
      root.selectKey = ""
      root.resetCursor()
      root.requestState()
    } else {
      root.resetDrag()
    }
  }

  // appRows/outputRows are only reassigned when their signature changes, so
  // this is the exact moment the cursor's row indices can go stale.
  onAppRowsChanged: root.clampCursor()
  onOutputRowsChanged: root.clampCursor()

  // Stored rules change appearance with the switch: dashed/dim while off,
  // solid pins once routing is live again.
  onRoutingOnChanged: {
    if (!root.opened) return
    root.buildRows()
    Qt.callLater(root.rebuildPatch)
  }

  function requestState() {
    if (!stateProc.running) stateProc.running = true
  }

  function clientKey(c) {
    if (Model.isExcludedClient(c)) return ""
    return Model.appKey({ binary: c.binary, appName: Model.stripInput(c.appName) })
  }

  function applyState(raw) {
    var obj
    try { obj = JSON.parse(raw) } catch (e) { return }
    if (!obj) return
    // Normalise before anything reads it. applyState used to assume
    // obj.sinkInputs was always an array, which holds for the current helper
    // but not for a short payload from an older or failing one — and a throw
    // here is unrecoverable, because it escapes before stateLoaded is set and
    // the panel never comes up again until the plugin is reloaded.
    if (!Array.isArray(obj.sinks)) obj.sinks = []
    if (!Array.isArray(obj.sinkInputs)) obj.sinkInputs = []
    if (!Array.isArray(obj.clients)) obj.clients = []
    if (!Array.isArray(obj.rules)) obj.rules = []
    if (!obj.labels || typeof obj.labels !== "object") obj.labels = {}
    if (!obj.sinkAliases || typeof obj.sinkAliases !== "object") obj.sinkAliases = {}
    root.stateError = obj.error || ""
    if (root.dragging) return

    root._clientCount = root._clientCount || {}

    if (obj.sinkInputs.length === 0 && root._hadInputs) {
      root._emptyStreak = (root._emptyStreak || 0) + 1
      if (root._emptyStreak < 3) return
    }
    if (obj.sinkInputs.length > 0) {
      root._hadInputs = true
      root._emptyStreak = 0
    } else {
      root._hadInputs = false
    }

    var present = {}
    var stableCl = 0
    var i
    for (i = 0; i < (obj.clients || []).length; ++i) {
      var cck = root.clientKey(obj.clients[i])
      if (!cck) continue
      present[cck] = 1
      root._clientCount[cck] = Math.min((root._clientCount[cck] || 0) + 1, 999)
      if (root._clientCount[cck] >= 3) stableCl++
    }
    var hk
    for (hk in root._clientCount) {
      if (!present[hk]) root._clientCount[hk] = 0
    }

    var sig = JSON.stringify([
      obj.sinks.map(function(s) { return [s.index, s.name, s.desc, s.available] }),
      obj.sinkInputs.map(function(i2) { return [i2.id, i2.sink, i2.sinkName] }),
      obj.rules,
      stableCl,
      obj.defaultSink || "",
      obj.labels || {},
      obj.sinkAliases || {}
    ])
    if (sig === root.stateSignature) return
    root.stateSignature = sig
    root.sinks = obj.sinks || []
    root.sinkInputs = obj.sinkInputs || []
    root.clients = obj.clients || []
    root.rules = obj.rules || []
    root.sinkLabels = obj.labels || {}
    root.sinkAliases = obj.sinkAliases || {}
    root.prunePendingWrites()
    root.defaultSinkName = obj.defaultSink || ""
    root.stateLoaded = true
    root.buildRows()
    Qt.callLater(root.rebuildPatch)
  }

  // ------------------------------------------------------------- row model

  function effectiveRules() {
    var out = []
    var seen = {}
    var i
    for (i = 0; i < root.rules.length; ++i) {
      var r = root.rules[i]
      // A pin left over from before the audio stack was excluded still names an
      // internal node. It cannot be honoured -- the helper will not steer that
      // node -- so rendering it would show a row the user can neither trust nor
      // reason about, and its sink would keep a ghost output row alive for a
      // routing that will never happen. Dropped here as well as in the helper's
      // list payload, so neither side depends on the other being current.
      if (Model.isExcludedClient({ appName: r.app, binary: r.binary })) continue
      var rk = Model.ruleKey(r)
      if (!seen[rk]) { seen[rk] = 1; out.push(r) }
    }
    for (i = 0; i < root.pendingWrites.length; ++i) {
      var w = root.pendingWrites[i]
      var wk = Model.ruleKey(w)
      if (w.sink === "__default__" || w.sink === "") {
        var kept = []
        for (var j = 0; j < out.length; ++j) if (Model.ruleKey(out[j]) !== wk) kept.push(out[j])
        out = kept
        delete seen[wk]
        continue
      }
      if (seen[wk]) {
        for (var k = 0; k < out.length; ++k) if (Model.ruleKey(out[k]) === wk) out[k] = w
      } else {
        out.push(w)
        seen[wk] = 1
      }
    }
    return out
  }

  function prunePendingWrites() {
    if (root.pendingWrites.length === 0) return
    var now = Date.now()
    var kept = []
    var changed = false
    var i, j
    for (i = 0; i < root.pendingWrites.length; ++i) {
      var w = root.pendingWrites[i]
      var wk = Model.ruleKey(w)
      var disk = null
      // Confirmed by identity overlap, not key equality. A false negative here
      // does not look like a failure: the write is dropped as "not confirmed"
      // and the user's pin silently reverts a second later.
      for (j = 0; j < root.rules.length; ++j) if (Model.identitiesOverlap(root.rules[j], w)) disk = root.rules[j]
      var wantRemoval = (w.sink === "__default__" || w.sink === "")
      var confirmed = wantRemoval ? disk === null : (disk !== null && disk.sink === w.sink)
      if (confirmed || now - (w.ts || 0) > 1000) {
        if (!confirmed) root.logEvent("pin not confirmed on disk, dropped key=" + wk + " sink=" + (w.sink || ""))
        changed = true
        continue
      }
      kept.push(w)
    }
    if (changed) {
      root.pendingWrites = kept
      root.buildRows()
      Qt.callLater(root.rebuildPatch)
    }
  }

  function buildRows() {
    var rowsMap = {}
    var order = []
    var i

    // Exact-key hit, else the first row whose identity set overlaps. A rule or a
    // client that names an app with a different field than the stream used (a
    // stream reported without application.process.binary keys on its node.name,
    // the rule for the same app keys on the binary) must land on the same row:
    // that mismatch is what drew one app as two rows, with the panel insisting
    // the second half was unrouted while the watcher moved it as one.
    function findRow(entry) {
      var exact = rowsMap[Model.appKey(entry)]
      if (exact) return exact
      for (var n = 0; n < order.length; ++n) {
        if (Model.identitiesOverlap(order[n], entry)) return order[n]
      }
      return null
    }
    function addRow(row) {
      rowsMap[row.key] = row
      order.push(row)
      return row
    }

    for (i = 0; i < root.sinkInputs.length; ++i) {
      var e = root.sinkInputs[i]
      var key = Model.appKey(e)
      var row = rowsMap[key]
      if (!row) {
        row = { key: key, label: Model.friendlyLabel(e), binary: e.binary || "", appName: e.appName || "", nodeName: e.nodeName || "", streams: [], rule: null, isPending: false, idle: false }
        addRow(row)
      }
      row.streams.push({ id: e.id, sink: e.sink, sinkName: e.sinkName || "", nodeName: e.nodeName || "" })
    }

    var effective = root.effectiveRules()
    for (i = 0; i < effective.length; ++i) {
      var r = effective[i]
      var k = Model.ruleKey(r)
      var target = findRow(r)
      if (target) {
        if (!target.rule) target.rule = r
      } else {
        var idleRow = { key: k, label: Model.friendlyLabel({ appName: r.app, binary: r.binary, nodeName: r.node }), binary: r.binary || "", appName: r.app || "", nodeName: r.node || "", streams: [], rule: r, isPending: false, idle: true }
        addRow(idleRow)
      }
    }

    for (i = 0; i < root.pendingWrites.length; ++i) {
      var pw = root.pendingWrites[i]
      if (!pw.sink || pw.sink === "__default__") {
        var pwRow = findRow(pw)
        if (pwRow) pwRow.pendingDefault = true
      }
    }

    for (i = 0; i < root.clients.length; ++i) {
      var c = root.clients[i]
      var ck = root.clientKey(c)
      if (!ck) continue
      var crow = findRow(c)
      if (crow) {
        if (crow.runIdle) {
          // friendlyLabel, not stripInput: an ALSA application reports a
          // "PipeWire ALSA [app]" name here, and stripInput would put that
          // wrapper back on the row this is meant to improve.
          var cleaned2 = Model.friendlyLabel(c)
          if (/^[A-Z]/.test(cleaned2) && !/^[A-Z]/.test(crow.label)) {
            crow.label = cleaned2
            crow.appName = cleaned2
          }
        }
        continue
      }
      root._clientCount = root._clientCount || {}
      if ((root._clientCount[ck] || 0) < 3) continue
      var cleaned = Model.stripInput(c.appName)
      var runRow = { key: ck, label: Model.friendlyLabel(c), binary: c.binary || "", appName: cleaned || "", nodeName: "", streams: [], rule: null, isPending: false, idle: true, runIdle: true }
      addRow(runRow)
    }

    // Fold anything that still names one app twice. Two streams of the same app
    // can differ in fields, so neither the rule nor the client loop above is
    // guaranteed to have joined them.
    order = Model.mergeRows(order)

    order.sort(function(a, b) {
      var la = String(a.label || "").toLowerCase()
      var lb = String(b.label || "").toLowerCase()
      return la < lb ? -1 : la > lb ? 1 : 0
    })

    // ids is in the signature because the fold is part of the row model: two
    // rows becoming one changes what is drawn, and a signature without it would
    // let the panel keep rendering the split.
    var appSig = JSON.stringify(order.map(function(r) {
      var sinks = []
      for (var si = 0; si < r.streams.length; ++si) sinks.push(r.streams[si].sinkName || "")
      return [r.key, r.ids || [], r.rule ? r.rule.sink : "", r.isPending ? 1 : 0, r.pendingDefault ? 1 : 0, r.idle ? 1 : 0, r.runIdle ? 1 : 0, r.label, sinks.sort().join(",")]
    }))
    if (appSig !== root._appRowsSig) {
      root._appRowsSig = appSig
      root.appRows = order
    }

    var outRows = []
    var sinkKeys = {}
    for (i = 0; i < root.sinks.length; ++i) {
      var s = root.sinks[i]
      outRows.push({ key: s.name, label: s.desc || s.name, sub: s.name, available: s.available, isDefault: false })
      sinkKeys[s.name] = 1
    }
    var effective2 = root.effectiveRules()
    for (i = 0; i < effective2.length; ++i) {
      var r2 = effective2[i]
      if (!r2.sink || r2.sink === "__default__") continue
      if (sinkKeys[r2.sink]) continue
      // Same device, different profile index: the helper is routing this app to
      // the live sink above, so a ghost row for the rule's stale name would show
      // one headset twice and claim the app was not routed.
      if (root.sinkAliases[r2.sink]) continue
      // An output a rule still points at but pactl no longer reports: a
      // disconnected bluetooth device, or an unplugged one. Name it from what
      // we last saw, not from the identifier, and leave it marked unavailable so
      // it renders ghosted.
      outRows.push({ key: r2.sink, label: root.sinkLabels[r2.sink] || Model.friendlySinkName(r2.sink), sub: "offline", isDefault: false, available: false, offline: true })
      sinkKeys[r2.sink] = 1
    }
    var outSig = JSON.stringify(outRows.map(function(o) {
      return [o.key, o.label, o.available === undefined ? "" : (o.available ? 1 : 0), o.offline ? 1 : 0]
    }))
    if (outSig !== root._outRowsSig) {
      root._outRowsSig = outSig
      root.outputRows = outRows
    }

    root.pinnedCount = 0
    for (i = 0; i < order.length; ++i) if (order[i].rule) root.pinnedCount++
    root.buildShortcutLayers()
  }

  function rowForKey(key) {
    for (var i = 0; i < root.appRows.length; ++i) if (root.appRows[i].key === key) return root.appRows[i]
    return null
  }

  function rowIndexForKey(key) {
    for (var i = 0; i < root.appRows.length; ++i) if (root.appRows[i].key === key) return i
    return -1
  }

  function outputIndexFor(name) {
    for (var i = 0; i < root.outputRows.length; ++i) if (root.outputRows[i].key === name) return i
    return -1
  }

  function targetsFor(row) {
    var list = []
    var pin = (row.rule && row.rule.sink && row.rule.sink !== "__default__") ? row.rule.sink : ""
    if (pin !== "") {
      // While routing is off the rule is stored but not in effect, so it draws
      // as a dashed "stored" line rather than a live pin.
      list.push({ name: pin, style: root.routingOn ? "pinned" : "stored" })
      return list
    }
    if (row.isPending) {
      list.push({ name: root.defaultSinkName, style: "pending" })
      return list
    }
    if (row.pendingDefault) {
      list.push({ name: root.defaultSinkName, style: "pending" })
      return list
    }
    if (row.streams.length > 0) {
      var actual = Model.distinctStreamTargets(row, root.defaultSinkName)
      if (actual.length > 0) return actual
    }
    list.push({ name: root.defaultSinkName, style: "default" })
    return list
  }

  // ------------------------------------------------------------ keyboard cursor

  function resetCursor() {
    root.cursorActive = false
    root.cursorSection = "header"
    root.cursorRow = 0
    root.appCursorKey = root.appRows.length > 0 ? root.appRows[0].key : ""
    root.outCursorKey = root.outputRows.length > 0 ? root.outputRows[0].key : ""
  }

  // The app the outputs column is targeting. Entering the outputs column from
  // an app row sets this, so Return/x/1-9 always have a subject even when the
  // cursor is parked on the output side.
  function currentAppRow() {
    if (root.appRows.length === 0) return null
    // Inside the apps column the cursor row is the source of truth, and
    // appCursorKey is updated to follow it. appCursorKey only takes over as the
    // remembered subject once the cursor has crossed into the outputs column,
    // where cursorRow indexes outputs instead of apps.
    if (root.cursorSection === "apps") {
      var active = root.appRows[Math.min(root.cursorRow, root.appRows.length - 1)]
      if (active) root.appCursorKey = active.key
      return active
    }
    if (root.appCursorKey !== "") {
      var r = root.rowForKey(root.appCursorKey)
      if (r) return r
    }
    root.appCursorKey = root.appRows[0].key
    return root.rowForKey(root.appCursorKey)
  }

  function currentOutputKey() {
    if (root.outputRows.length === 0) return ""
    // Mirror of currentAppRow: the row is authoritative while the cursor is in
    // the outputs column, outCursorKey only remembers it afterwards.
    if (root.cursorSection === "outputs") {
      var active = root.outputRows[Math.min(root.cursorRow, root.outputRows.length - 1)]
      if (active) root.outCursorKey = active.key
      return root.outCursorKey
    }
    if (root.outCursorKey !== "" && root.outputIndexFor(root.outCursorKey) >= 0) return root.outCursorKey
    root.outCursorKey = root.outputRows[0].key
    return root.outCursorKey
  }

  // Keep the cursor on the same subject across a rebuild: re-resolve the
  // remembered keys to fresh indices, and fall back to a clamp only when the
  // subject is genuinely gone. cursorRow has to follow the re-resolved key of
  // whichever column is active, or the highlight and the row would disagree.
  function clampCursor() {
    if (root.outputRows.length === 0) {
      root.outCursorKey = ""
    } else {
      var oi = root.outputIndexFor(root.outCursorKey)
      oi = oi >= 0 ? oi : 0
      root.outCursorKey = root.outputRows[oi].key
      if (root.cursorSection === "outputs") root.cursorRow = oi
    }
    if (root.appRows.length === 0) {
      root.appCursorKey = ""
    } else {
      var ai = root.rowIndexForKey(root.appCursorKey)
      ai = ai >= 0 ? ai : 0
      root.appCursorKey = root.appRows[ai].key
      if (root.cursorSection === "apps") root.cursorRow = ai
    }
    if (root.cursorSection === "header") return
    var max = root.cursorRowCount - 1
    root.cursorRow = Math.max(0, Math.min(root.cursorRow, max))
  }

  function moveCursor(delta) {
    if (root.cursorSection === "header") {
      if (delta > 0 && root.cursorRowCount > 0) {
        root.cursorSection = "apps"
        root.syncCursorRow()
      }
      return
    }
    if (delta < 0 && root.cursorRow === 0) {
      root.cursorSection = "header"
      return
    }
    root.cursorRow = Math.max(0, Math.min(root.cursorRow + delta, root.cursorRowCount - 1))
    root.syncCursorRow()
  }

  function moveCursorH(delta) {
    if (root.cursorSection === "header") return
    if (delta > 0) {
      if (root.cursorSection === "apps") {
        var row = root.currentAppRow()
        if (!row) return
        root.appCursorKey = row.key
        // Start on the output this app is actually on, so Right lands on
        // something meaningful rather than an arbitrary row.
        var targets = root.targetsFor(row)
        var want = targets.length > 0 ? targets[0].name : root.defaultSinkName
        var oi = root.outputIndexFor(want)
        root.cursorRow = oi >= 0 ? oi : root.cursorRow
        // Switch columns before syncing: the resolvers read cursorRow against
        // the column they are in, so the new row has to be resolved as an
        // output, not as the app row it was borrowed from.
        root.cursorSection = "outputs"
        root.syncCursorRow()
      }
      return
    }
    if (root.cursorSection === "outputs") {
      root.cursorSection = "apps"
      var ai = root.rowIndexForKey(root.appCursorKey)
      if (ai >= 0) root.cursorRow = ai
      root.syncCursorRow()
    }
  }

  // Push the active section's subject into the shared hover properties, which
  // is what the row highlights and the canvas already read. No cursor-specific
  // rendering needed, and mouse hover stays the same visual language.
  function syncCursorRow() {
    if (root.cursorSection === "outputs") {
      var ok = root.currentOutputKey()
      root.hoverTarget = root.cursorActive ? ok : ""
      root.hoverAppKey = ""
      return
    }
    var key = ""
    if (root.cursorSection === "apps" && root.cursorActive) {
      var row = root.currentAppRow()
      if (row) key = row.key
    }
    root.hoverAppKey = key
    root.hoverTarget = ""
  }

  function setHeaderCursor() {
    root.cursorActive = true
    root.cursorSection = "header"
    root.hoverAppKey = ""
    root.hoverTarget = ""
  }

  function toggleRoutingFromCursor() {
    if (root.hostWidget && root.hostWidget.setWatchEnabled)
      root.hostWidget.setWatchEnabled(!root.routingOn)
  }

  function activateCursor() {
    if (root.cursorSection === "header") {
      root.toggleRoutingFromCursor()
      return
    }
    var row = root.currentAppRow()
    var out = root.currentOutputKey()
    if (!row || !out) return
    root.commitLink(row.key, out)
  }

  function deleteCursor() {
    var row = root.currentAppRow()
    if (!row) return
    root.unpinKey(row.key)
  }

  function quickRouteCursor(digit) {
    var n = parseInt(digit, 10)
    if (!(n >= 1 && n <= 9)) return
    if (root.outputRows.length < n) return
    var row = root.currentAppRow()
    if (!row) return
    root.commitLink(row.key, root.outputRows[n - 1].key)
  }

  // Allocate the shortcut letters for the current row model: the sources take
  // the first letters (in display order), the tail of the alphabet is what the
  // outputs past #9 get to pick from. Called from buildRows so the badges track
  // every re-sort.
  function buildShortcutLayers() {
    var used = {}
    var i
    for (i = 0; i < root.reservedShortcuts.length; ++i) used[root.reservedShortcuts.charAt(i)] = 1
    var letters = []
    var pool = "abcdefghijklmnopqrstuvwxyz"
    for (i = 0; i < pool.length; ++i) {
      var ch = pool.charAt(i)
      if (!used[ch]) letters.push(ch)
    }
    var slots = []
    for (i = 0; i < root.appRows.length; ++i) slots.push(i < letters.length ? letters[i] : "")
    var tail = []
    for (i = slots.length; i < letters.length; ++i) tail.push(letters[i])
    root.shortcutLetters = slots
    root.shortcutTail = tail
  }

  function sourceBadge(idx) {
    if (idx >= 0 && idx < root.shortcutLetters.length) return root.shortcutLetters[idx]
    return ""
  }

  function outputBadge(idx) {
    if (idx >= 0 && idx < 9) return String(idx + 1)
    var t = idx - 9
    if (t >= 0 && t < root.shortcutTail.length) return root.shortcutTail[t]
    return ""
  }

  // The keycap background behind a shortcut letter. A wash of textColor with an
  // explicit alpha, not a sibling Text dimmed by container opacity -- alpha kept
  // on the fill keeps the letter itself independent of the box. The hot state
  // (row selected / hovered) raises the fill so the badge reads as armed.
  function badgeFill(hot) {
    return Qt.rgba(root.textColor.r, root.textColor.g, root.textColor.b, hot ? 0.32 : 0.18)
  }

  // 'a'..'z' lands the keyboard cursor on the matching source row and leaves it
  // armed (selectKey) so a following 1-9 routes that source. currentAppRow()
  // reads appCursorKey, so the subject survives even after the mouse steals the
  // highlight. Rows past the alphabet have no letter and cannot be chosen this
  // way -- buildRows still sorts them in, and digits/drag reach them. Returns
  // true when the letter named a source.
  function selectSourceByLetter(letter) {
    var want = String(letter).toLowerCase()
    if (want.length !== 1) return false
    var i
    for (i = 0; i < root.shortcutLetters.length; ++i) {
      if (root.shortcutLetters[i] === want) {
        root.cursorActive = true
        root.cursorSection = "apps"
        root.cursorRow = i
        root.appCursorKey = root.appRows[i].key
        root.selectKey = root.appRows[i].key
        root.syncCursorRow()
        root.ensureCursorVisible()
        root.logEvent("shortcut select " + want.toUpperCase() + " -> " + root.appRows[i].label)
        return true
      }
    }
    return false
  }

  // Outputs past #9 carry letter badges instead of digits (the alphabet tail the
  // sources did not use). Pressing one routes the current source there, exactly
  // as a digit would. Sources get first pick of the letters, so a letter can
  // never mean both a source and an output. Mirrors quickRouteCursor.
  function routeByOutputLetter(letter) {
    var want = String(letter).toLowerCase()
    if (want.length !== 1) return false
    var t
    for (t = 0; t < root.shortcutTail.length; ++t) {
      if (root.shortcutTail[t] === want) {
        var n = t + 10
        if (root.outputRows.length < n) return false
        var row = root.currentAppRow()
        if (!row) return false
        root.commitLink(row.key, root.outputRows[n - 1].key)
        root.syncCursorRow()
        return true
      }
    }
    return false
  }

  // The built-in panels keep the focused row inside the viewport; without this
  // j/k can walk the cursor off-screen. There is no ListView here, so do it
  // against the Flickable directly.
  function ensureCursorVisible() {
    if (!routerScroll) return
    var maxY = Math.max(0, routerScroll.contentHeight - routerScroll.height)
    if (maxY <= 0) return
    // The two columns have their own row steps, so the row the cursor is on is
    // only as tall as the column it currently sits in.
    var step = root.cursorSection === "outputs" ? root.outRowStep : root.rowStep
    var rowH = root.cursorSection === "outputs" ? root.outRowH : root.rowH
    var top = root.cursorRow * step
    var bottom = top + rowH
    var margin = Style.space(6)
    if (root.cursorSection === "header" || top < routerScroll.contentY + margin) {
      routerScroll.contentY = Math.max(0, Math.min(maxY, top - margin))
    } else if (bottom > routerScroll.contentY + routerScroll.height - margin) {
      routerScroll.contentY = Math.max(0, Math.min(maxY, bottom + margin - routerScroll.height))
    }
  }

  // ------------------------------------------------------------- interaction

  function startDragAt(x, y) {
    var idx = Math.floor(y / root.rowStep)
    if (idx < 0 || idx >= root.appRows.length) return
    var row = root.appRows[idx]
    root.dragRowIndex = idx
    root.dragKey = row.key
    root.selectKey = row.key
    root.dragging = true
    root.ghostX = x
    root.ghostY = y
    root.ghostFrom = root.dotCenterFor(row.key, "app")
    root.logEvent("drag start key=" + row.key + " app=" + (row.appName || "") + " bin=" + (row.binary || "") + " node=" + (row.nodeName || ""))
    linkCanvas.requestPaint()
  }

  function updateDragAt(x, y) {
    root.ghostX = x
    root.ghostY = y
    root.hoverTarget = root.outputAt(x, y)
    linkCanvas.requestPaint()
  }

  function endDragAt(x, y) {
    var target = root.outputAt(x, y)
    if (target === null) target = root.snapOutputAt(x, y)
    var overApp = root.rowKeyAt(x, y)
    root.dragging = false
    root.hoverTarget = ""
    root.hoverAppKey = ""
    root.ghostFrom = null
    linkCanvas.requestPaint()
    if (target !== null) {
      root.commitLink(root.dragKey, target)
      root.dragRowIndex = -1
      root.dragKey = ""
      root.selectKey = ""
      return
    }
    if (overApp === root.dragKey) {
      // plain click on the same row — arm click-to-click selection
      root.selectKey = root.dragKey
    } else {
      root.selectKey = ""
    }
    root.dragRowIndex = -1
    root.dragKey = ""
    Qt.callLater(root.requestState)
  }

  function snapOutputAt(x, y) {
    var pad = Style.space(12)
    if (outputRepeater.count === 0) return null
    if (x < outCol.x - pad || x > outCol.x + outCol.width + pad) return null
    // outRowStep, not rowStep: despite sharing one row height, index ranges
    // over the two columns still belong to their own grids, and outputAt above
    // divides the same y by outRowStep. Using rowStep here meant a snap drop
    // landing outside the real row — or short of the last one — whenever the
    // source rows happened to be taller or shorter than the output rows, so
    // the drag snapped to the wrong output. Which row is hit must not depend
    // on how tall the other column is.
    if (y < 0 || y >= root.outputRows.length * root.outRowStep) return null
    var idx = Math.floor(y / root.outRowStep)
    if (idx >= root.outputRows.length) return null
    var key = root.outputRows[idx].key
    if (key === "__default__") return null
    if (x < outCol.x) root.logEvent("snap drop x=" + Math.round(x) + " y-row=" + idx + " -> " + key)
    return key
  }

  function resetDrag() {
    root.dragging = false
    root.dragRowIndex = -1
    root.dragKey = ""
    root.selectKey = ""
    root.hoverTarget = ""
    root.hoverAppKey = ""
    root.ghostFrom = null
    linkCanvas.requestPaint()
  }

  function badgeHit(x, y, row) {
    var inRow = y - Math.floor(y / root.rowStep) * root.rowStep
    if (inRow < 0 || inRow >= root.rowH) return false
    var cx = root.appDotXFor(row)
    var half = Style.space(9)
    return x >= cx - half && x <= cx + half
  }

  function rowKeyAt(x, y) {
    if (appRepeater.count === 0) return ""
    if (y < 0 || y >= appRepeater.count * root.rowStep) return ""
    if (x < 0 || x > appCol.width) return ""
    var idx = Math.floor(y / root.rowStep)
    if (idx >= root.appRows.length) return ""
    return root.appRows[idx].key
  }

  function outputAt(x, y) {
    if (outputRepeater.count === 0) return null
    if (x < outCol.x || x > outCol.x + outCol.width) return null
    if (y < 0 || y >= root.outputRows.length * root.outRowStep) return null
    var idx = Math.floor(y / root.outRowStep)
    if (idx >= root.outputRows.length) return null
    var key = root.outputRows[idx].key
    if (key === "__default__") return null
    return key
  }

  function commitLink(key, outName) {
    var row = root.rowForKey(key)
    root.selectKey = ""
    if (!row) return
    var sinkArg = (outName === "__default__") ? "__default__" : outName
    // Routing off: persist the rule but leave the stream alone — the watcher
    // applies it on the next switch-on. A reset still moves, because "every
    // stream is already on the default" is exactly what off means.
    var storeOnly = !root.routingOn && sinkArg !== "__default__"
    root.logEvent("link " + (storeOnly ? "store-only " : "") + "key=" + key + " app=" + (row.appName || "") + " bin=" + (row.binary || "") + " target=" + (sinkArg === "__default__" ? "_default_" : sinkArg))
    root.pendingWrites = root.pendingWrites.filter(function(w) {
      return !Model.identitiesOverlap(row, w)
    })
    if (sinkArg !== "__default__") {
      root.pendingWrites.push({
        app: row.appName || "",
        binary: row.binary || "",
        node: row.nodeName || "",
        sink: sinkArg,
        ts: Date.now()
      })
    }
    root.buildRows()
    Qt.callLater(root.rebuildPatch)
    Quickshell.execDetached(["python3", root.helperPath(), storeOnly ? "set-rule" : "set-sink", row.appName || "", row.binary || "", row.nodeName || "", sinkArg])
    root.refreshAfterCommit()
  }

  function unpinKey(key) {
    var row = root.rowForKey(key)
    if (!row) return
    root.logEvent("unpin key=" + key + " app=" + (row.appName || "") + " bin=" + (row.binary || ""))
    root.pendingWrites = root.pendingWrites.filter(function(w) {
      return !Model.identitiesOverlap(row, w)
    })
    root.pendingWrites.push({
      app: row.appName || "",
      binary: row.binary || "",
      node: row.nodeName || "",
      sink: "__default__",
      ts: Date.now()
    })
    root.selectKey = ""
    root.buildRows()
    Qt.callLater(root.rebuildPatch)
    Quickshell.execDetached(["python3", root.helperPath(), "set-sink", row.appName || "", row.binary || "", row.nodeName || "", "__default__"])
    root.refreshAfterCommit()
  }

  function logEvent(msg) {
    console.log("[petealeon.router] " + msg)
  }

  function refreshAfterCommit() {
    root.requestState()
    commitRetry.restart()
  }

  Timer {
    id: commitRetry
    interval: 200
    onTriggered: {
      root.requestState()
      root.prunePendingWrites()
    }
  }

  // ------------------------------------------------------------- patch lines

  function dotCenterFor(id, side) {
    if (side === "app") {
      var ai = root.rowIndexForKey(id)
      if (ai < 0) return null
      return { x: root.appDotXFor(root.appRows[ai]), y: ai * root.rowStep + root.rowH * 0.5 }
    }
    var oi = root.outputIndexFor(id)
    if (oi < 0) return null
    return {
      x: outCol.x + root.outDotX,
      y: oi * root.outRowStep + root.outDotCenterY(root.outputRows[oi])
    }
  }

  function rebuildPatch() {
    var lines = []
    var i, t
    for (i = 0; i < root.appRows.length; ++i) {
      var row = root.appRows[i]
      var tg = root.targetsFor(row)
      for (t = 0; t < tg.length; ++t) {
        var oi = root.outputIndexFor(tg[t].name)
        if (oi < 0) continue
        lines.push({ from: row.key, to: root.outputRows[oi].key, style: tg[t].style })
      }
    }
    root.lineSpecs = lines
    linkCanvas.requestPaint()
  }

  function bezierAt(p0, p1, p2, p3, t) {
    var u = 1 - t
    var uu = u * u
    var tt = t * t
    return {
      x: uu * u * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + tt * t * p3.x,
      y: uu * u * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + tt * t * p3.y
    }
  }

  function strokeLine(ctx, l) {
    var col = root.lineColor(l.style)
    var w = 1.4
    var dash = []
    var a = 0.72
    var glow = false
    var endpoint = false
    if (l.style === "pinned") {
      w = 2
      a = 0.95
      glow = true
      endpoint = true
    } else if (l.style === "pending") {
      w = 1.6
      a = 0.6
      endpoint = true
    } else if (l.style === "stored") {
      // Saved but not in effect (routing is off). Dashed, dim, and with no
      // endpoint dot — a solid line with a dot here would claim the stream is
      // actually sitting on that output.
      w = 1.6
      a = 0.5
      dash = [3, 4]
    } else if (l.style === "live") {
      w = 1.4
      a = 0.85
    } else if (l.style === "ghost") {
      w = 2.4
      a = 0.95
      dash = [4, 5]
    }
    if (glow) {
      ctx.strokeStyle = Qt.rgba(col.r, col.g, col.b, a * 0.22)
      ctx.lineWidth = w + 4
      ctx.setLineDash([])
      ctx.beginPath()
      ctx.moveTo(l.x1, l.y1)
      ctx.bezierCurveTo(l.x1 + root.connectorLever, l.y1, l.x2 - root.connectorLever, l.y2, l.x2, l.y2)
      ctx.stroke()
    }
    ctx.strokeStyle = Qt.rgba(col.r, col.g, col.b, a)
    ctx.lineWidth = w
    ctx.setLineDash(dash)
    ctx.beginPath()
    ctx.moveTo(l.x1, l.y1)
    ctx.bezierCurveTo(l.x1 + root.connectorLever, l.y1, l.x2 - root.connectorLever, l.y2, l.x2, l.y2)
    ctx.stroke()
    ctx.setLineDash([])
    if (endpoint) {
      ctx.beginPath()
      ctx.arc(l.x2, l.y2, 3, 0, 2 * Math.PI)
      ctx.fillStyle = Qt.rgba(col.r, col.g, col.b, a)
      ctx.fill()
    }
  }

  // ---------------------------------------------------------------- panel UI

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.barIdentity
    bar: root.bar
    open: root.opened
    // Placement is overridden by the card x/y Bindings above. This stays false
    // so that if root.card ever fails to resolve, the shell's fallback is
    // icon-centred rather than screen-centred.
    centerOnBar: false
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(400))
    contentHeight: panel.fittedContentHeight(routerColumn.implicitHeight, Style.space(520))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onMoveRequested: function(dx, dy) {
        // First arrow only wakes the cursor: it must not also move or scroll,
        // or the panel jumps the moment it opens under a stray keypress.
        if (!root.cursorActive) {
          root.cursorActive = true
          root.syncCursorRow()
          root.ensureCursorVisible()
          return
        }
        if (dy !== 0) root.moveCursor(dy)
        else if (dx !== 0) root.moveCursorH(dx)
        root.syncCursorRow()
        root.ensureCursorVisible()
      }
      onActivateRequested: {
        if (!root.cursorActive) { root.cursorActive = true; root.syncCursorRow(); return }
        root.activateCursor()
      }
      onDeleteRequested: {
        if (!root.cursorActive) return
        root.deleteCursor()
        root.syncCursorRow()
      }
      onTextKey: function(t) {
        if (t >= "1" && t <= "9") {
          if (!root.cursorActive) { root.cursorActive = true; root.syncCursorRow() }
          root.quickRouteCursor(t)
          root.syncCursorRow()
          return
        }
        if (t === "r" || t === "R") {
          root.toggleRoutingFromCursor()
          return
        }
        if (/^[a-zA-Z]$/.test(t)) {
          if (!root.cursorActive) { root.cursorActive = true; root.syncCursorRow() }
          // Sources claim letters first; any letter the sources did not take
          // belongs to an output past #9 and routes there instead.
          if (!root.selectSourceByLetter(t)) root.routeByOutputLetter(t)
        }
      }
    }

    Flickable {
      id: routerScroll
      anchors.fill: parent
      contentWidth: width
      contentHeight: routerColumn.implicitHeight
      clip: true
      boundsBehavior: Flickable.StopAtBounds
      interactive: contentHeight > height

      Column {
        id: routerColumn
        width: routerScroll.width
        spacing: Style.spacing.controlGap

      PanelHero {
        id: hero
        width: parent.width
        title: "Audio Router"
        meta: "drag app → output\nclick the ring to unlink\na–z source · 1–9 route · r on/off"
        foreground: root.textColor
        fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
        iconOpacity: root.routingOn ? 1.0 : 0.5
        iconComponent: Component {
          Text {
            anchors.centerIn: parent
            font.family: hero.fontFamily
            font.pixelSize: Style.font.display
            color: root.textColor
            // Names are text, never markup: see the selftest guard.
            textFormat: Text.PlainText
            text: root.label
          }
        }

        trailingControl: Component {
          ToggleSwitch {
            id: powerSwitch
            checked: root.routingOn
            foreground: hero.foreground
            hasCursor: root.headerHasCursor
            onHovered: function(on) { if (on) root.setHeaderCursor() }
            onToggled: {
              if (root.hostWidget && root.hostWidget.setWatchEnabled)
                root.hostWidget.setWatchEnabled(!root.routingOn)
            }

            PanelToolTip {
              visible: powerSwitch.containsMouse
              text: root.toggleHint
              fontFamily: hero.fontFamily
            }
          }
        }
      }

      // Degraded pactl beats the "routing off" note — an unreadable pactl
      // means routing cannot work at all, regardless of the switch position.
      // A failed revert outranks both: the switch says off while audio is
      // still pinned, and saying "edits kept, applied when switched on" there
      // would be a lie about the current state.
      Text {
        id: statusNote
        width: parent.width
        visible: root.stateError !== "" || root.restoreError !== "" || !root.routingOn
        font.pixelSize: Style.font.caption
        font.family: root.bar ? root.bar.fontFamily : Style.font.family
        color: root.stateError !== "" || root.restoreError !== "" ? Qt.rgba(0.85, 0.66, 0.24, 1) : root.textColor
        opacity: root.stateError !== "" || root.restoreError !== "" ? 1.0 : 0.6
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.WordWrap
        textFormat: Text.PlainText
        text: root.stateError !== ""
          ? "routing unavailable — " + root.stateError
          : root.restoreError !== ""
            ? "routing off — some apps are still routed: " + root.restoreError
            : "routing off — edits kept, applied when switched on"
      }

      PanelSeparator {
        foreground: root.textColor
      }

      Item {
        id: patchArea
        width: parent.width
        height: Math.max(root.appRows.length * root.rowStep, root.outputRows.length * root.outRowStep)
        // While routing is off, drag/drop still works (edits are kept and
        // applied when the switch comes back on), but the whole patch is dimmed
        // so nothing reads as actively routed. The statusNote above carries the
        // reason.
        opacity: root.routingOn ? 1.0 : 0.55

        Column {
          id: appCol
          x: 0
          y: 0
          width: parent.width - outCol.width
          spacing: 0
          z: 2

          Repeater {
            id: appRepeater
            model: root.appRows
            delegate: Component {
                Item {
                  id: appDlg
                  required property var model
                  readonly property string dkey: model.key
                  width: appCol.width
                  height: root.rowStep
                  Component.onCompleted: root.noteDotX(appDlg.dkey, root.appDotXForWidth(appMetrics.advanceWidth))
                  Component.onDestruction: root.clearDotX(appDlg.dkey)

                Rectangle {
                  anchors.fill: parent
                  radius: Style.space(4)
                  // Two tiers so a plain click that arms click-to-click
                  // (selectKey) stays visibly selected instead of blinking off
                  // with the cursor. Built from the theme accent, not the bare
                  // string property — accent.r was once read off "accent",
                  // which is typed string, so every .r/.g/.b was undefined and
                  // the wash degraded to transparent black on every theme.
                  color: (root.dragKey === appDlg.dkey || root.selectKey === appDlg.dkey)
                    ? root.rowSelectedFill
                    : (root.hoverAppKey === appDlg.dkey ? root.rowHoverFill : "transparent")
                  border.width: (root.dragKey === appDlg.dkey || root.selectKey === appDlg.dkey) ? 1 : 0
                  border.color: root.rowSelectedBorder
                }

                Item {
                  id: appLine
                  anchors.top: parent.top
                  width: parent.width
                  height: root.rowH

                  // Shortcut keycap: the letter that selects this row, drawn on a small
                  // filled square so the hint reads as a key rather than as text
                  // that belongs to the row. Uppercase to match the meta hint;
                  // the row itself is chosen case-insensitively. Sits just left
                  // of the label so its spacing mirrors the output keycaps on
                  // the far side.
                  Rectangle {
                    id: appBadge
                    x: Style.space(10)
                    width: Style.space(14)
                    height: Style.space(14)
                    radius: Style.space(4)
                    anchors.verticalCenter: parent.verticalCenter
                    color: root.badgeFill(root.dragKey === appDlg.dkey || root.selectKey === appDlg.dkey || root.hoverAppKey === appDlg.dkey)

                    Text {
                      anchors.centerIn: parent
                      horizontalAlignment: Text.AlignHCenter
                      font.pixelSize: Style.font.caption
                      font.bold: true
                      textFormat: Text.PlainText
                      text: root.sourceBadge(model.index).toUpperCase()
                      color: root.accent
                      opacity: (root.dragKey === appDlg.dkey || root.selectKey === appDlg.dkey) ? 1.0 : 0.8
                    }
                  }

                  // Not an Item, so it draws nothing and takes no `visible`.
                  // Declares exactly what appLabel declares -- pixelSize, and
                  // deliberately no family, so both resolve the same default
                  // font and the measured width is the width actually drawn.
                  TextMetrics {
                    id: appMetrics
                    font.pixelSize: Style.font.body
                    text: model.label
                  }

                  Text {
                    id: appLabel
                    x: root.appDotX + root.labelPad
                    anchors.verticalCenter: parent.verticalCenter
                    width: root.appLabelMaxW - (model.streams.length > 1 ? Style.space(18) : 0)
                    elide: Text.ElideRight
                    font.pixelSize: Style.font.body
                    color: root.textColor
                    opacity: (model.streams.length === 0 && !model.rule && !model.isPending) ? 0.55 : 1.0
                    textFormat: Text.PlainText
                    text: model.label
                  }

                  Text {
                    visible: model.streams.length > 1
                    anchors.right: parent.right
                    anchors.rightMargin: Style.space(6)
                    anchors.verticalCenter: parent.verticalCenter
                    font.pixelSize: Style.font.caption
                    color: root.textColor
                    opacity: 0.5
                    textFormat: Text.PlainText
                    text: String(model.streams.length)
                  }

                  Rectangle {
                    id: appDot
                    width: 6
                    height: 6
                    radius: 3
                    // Sits just past the end of the name, so a short app keeps
                    // its circle close instead of stranded at the column edge.
                    x: root.appDotXForWidth(appMetrics.advanceWidth)
                    anchors.verticalCenter: parent.verticalCenter
                    onXChanged: root.noteDotX(appDlg.dkey, x)
                    color: (model.rule || model.pendingDefault) ? root.userRouteColor : root.textColor
                    opacity: model.streams.length === 0 ? 0.25 : 0.6

                    Rectangle {
                    id: appRing
                    anchors.centerIn: parent
                    width: 13
                    height: 13
                    radius: 6.5
                    color: "transparent"
                    visible: !!(model.rule || model.pendingDefault)
                    border.width: 1.5
                    border.color: root.userRouteColor
                    MouseArea {
                      anchors.fill: parent
                      acceptedButtons: Qt.NoButton
                      cursorShape: Qt.PointingHandCursor
                    }
                  }
                  }
                }
              }
            }
          }
        }

        Column {
          id: outCol
          x: parent.width - width
          y: 0
          width: root.outColW
          spacing: 0
          z: 2

          Repeater {
            id: outputRepeater
            model: root.outputRows
            delegate: Component {
              Item {
                id: outDlg
                required property var model
                readonly property string okey: model.key
                width: outCol.width
                height: root.outRowStep
                // onYChanged below already fires on the first binding
                // evaluation; these make the contract explicit and cover the
                // destruction case, which a y change never does.
                Component.onCompleted: root.noteOutDotY(outDlg.okey, outDot.y + 3)
                Component.onDestruction: root.clearOutDotY(outDlg.okey)

                Rectangle {
                  anchors.fill: parent
                  radius: Style.space(4)
                  // Highlights on any hoverTarget, not just while dragging: the
                  // keyboard cursor parks on an output without a drag (see
                  // syncCursorRow) and that row must read as selected too. The
                  // fill tier keeps the drop-target (drag) distinct from a
                  // mere cursor stop, and the hairline border marks the drop
                  // target so a hover wash can't be mistaken for armed routing.
                  color: root.hoverTarget === outDlg.okey
                    ? (root.dragging ? root.rowSelectedFill : root.rowHoverFill)
                    : "transparent"
                  border.width: (root.dragging && root.hoverTarget === outDlg.okey) ? 1 : 0
                  border.color: root.rowSelectedBorder
                }

                Item {
                  anchors.top: parent.top
                  width: parent.width
                  height: root.outRowH

                  // Shortcut keycap: the digit (or, past #9, letter) that routes the current
                  // source here, on the same filled square as the source badges.
                  // Anchored to the output row's right edge, away from the patch
                  // lines and the out-dot on the left, so the hint is never
                  // crossed by a route.
                  Rectangle {
                    id: outBadge
                    anchors.right: parent.right
                    anchors.rightMargin: Style.space(6)
                    anchors.verticalCenter: parent.verticalCenter
                    width: Style.space(14)
                    height: Style.space(14)
                    radius: Style.space(4)
                    color: root.badgeFill(root.hoverTarget === outDlg.okey)

                    Text {
                      anchors.centerIn: parent
                      horizontalAlignment: Text.AlignHCenter
                      font.pixelSize: Style.font.caption
                      font.bold: true
                      textFormat: Text.PlainText
                      text: root.outputBadge(model.index).toUpperCase()
                      color: root.accent
                      opacity: root.hoverTarget === outDlg.okey ? 1.0 : 0.8
                    }
                  }

                  Text {
                    id: outLabel
                    x: root.outDotX + Style.space(10)
                    anchors.verticalCenter: parent.verticalCenter
                    // 6 badge margin + 14 badge width + 6 label gap stops the
                    // wrapped lines short of the right-hand keycap.
                    width: outCol.width - (x + Style.space(26)) - (model.offline ? Style.space(34) : 0)
                    // Wrap rather than elide: the tail of an output name is the
                    // informative part, and an ellipsis would replace exactly
                    // that. Two lines of ~20 characters cover every name seen
                    // here. maximumLineCount stays as a floor under the row
                    // height -- a pathological name degrades to an ellipsis
                    // instead of spilling out of its row.
                    wrapMode: Text.WordWrap
                    maximumLineCount: 2
                    elide: Text.ElideRight
                    font.pixelSize: Style.font.body
                    color: root.textColor
                    opacity: model.available === false ? 0.35 : 1.0
                    // The name here can be a bluetooth device's advertised
                    // name (Panel.qml builds this row from sinkLabels), i.e.
                    // attacker-controlled: AutoText would fetch an <img src>.
                    textFormat: Text.PlainText
                    text: model.label
                  }

                  Text {
                    visible: model.offline === true
                    anchors.right: parent.right
                    // Clear the shortcut keycap on the far right: 6 margin + 14
                    // badge + 6 gap.
                    anchors.rightMargin: Style.space(26)
                    anchors.verticalCenter: parent.verticalCenter
                    font.pixelSize: Style.font.caption
                    color: root.textColor
                    opacity: 0.4
                    textFormat: Text.PlainText
                    text: model.sub || "offline"
                  }

                  Rectangle {
                    id: outDot
                    width: 6
                    height: 6
                    radius: 3
                    // The middle of the output's line block, not its first line.
                    // A wrapped name reads as line 1 plus line 2, and the anchor
                    // for "this is the output this route lands on" is the whole
                    // block, so the dot belongs halfway between the two lines.
                    //
                    // Centring on the parent Item (the output row's content box)
                    // splits the difference for one-line names -- the dot stays
                    // where it has always sat, on the row centre -- and for a
                    // two-line name it stops riding line 1 half a line box up,
                    // which made every "straight across" link from a source go
                    // uphill.
                    //
                    // anchors.verticalCenter does the division once, so there is
                    // no offset to drift out of step with a font change. Do not
                    // reach for outLabel.y here: under the old scheme it shipped
                    // the row-relative top of the block, and combining it with
                    // the row height double-counts the offset.
                    anchors.verticalCenter: parent.verticalCenter
                    x: root.outDotX - 3
                    // Publish the centre, not the left/top edge, so the reader
                    // gets the same point the patch line's endpoint is drawn at.
                    onYChanged: root.noteOutDotY(outDlg.okey, y + 3)
                    color: root.accent
                    opacity: 0.7
                  }
                }
              }
            }
          }
        }

        Canvas {
          id: linkCanvas
          anchors.fill: parent
          z: 1
          clip: true
          onPaint: {
            var ctx = getContext("2d")
            if (!ctx) return
            ctx.clearRect(0, 0, width, height)
            var i
            for (i = 0; i < root.lineSpecs.length; ++i) {
              var sp = root.lineSpecs[i]
              var pf = root.dotCenterFor(sp.from, "app")
              var pt = root.dotCenterFor(sp.to, "out")
              if (!pf || !pt) continue
              root.strokeLine(ctx, {
                x1: pf.x, y1: pf.y, x2: pt.x, y2: pt.y, style: sp.style
              })
            }
            if (root.dragging && root.dragRowIndex >= 0) {
              var gy1 = root.dragRowIndex * root.rowStep + root.rowH * 0.5
              var gx1 = root.appDotXFor(root.appRows[root.dragRowIndex])
              if (root.ghostFrom) {
                gx1 = root.ghostFrom.x
                gy1 = root.ghostFrom.y
              }
              root.strokeLine(ctx, {
                x1: gx1,
                y1: gy1,
                x2: root.ghostX,
                y2: root.ghostY,
                style: "ghost"
              })
            }
            ctx.setLineDash([])
          }
          onWidthChanged: Qt.callLater(root.rebuildPatch)
          onHeightChanged: Qt.callLater(root.rebuildPatch)
        }

        MouseArea {
          id: patchMouse
          anchors.fill: parent
          z: 1
          hoverEnabled: true
          preventStealing: true
          acceptedButtons: Qt.LeftButton

          onPositionChanged: (m) => {
            // Mirror of rowKeyAt for the output column. hoverAppKey owns the
            // app side and hoverTarget the output side, so a mouse hover must
            // light the row under it in whichever column it is in -- the
            // output highlight previously only appeared while dragging or from
            // the keyboard cursor (syncCursorRow), never from a bare hover.
            root.hoverAppKey = root.rowKeyAt(m.x, m.y)
            root.hoverTarget = root.outputAt(m.x, m.y) || ""
            if (root.dragging) root.updateDragAt(m.x, m.y)
          }

          onExited: {
            root.hoverAppKey = ""
            root.hoverTarget = ""
          }

          onPressed: (m) => {
            var akey = root.rowKeyAt(m.x, m.y)
            if (akey !== "") {
              var arow = root.rowForKey(akey)
              if (arow && (arow.rule || arow.pendingDefault) && root.badgeHit(m.x, m.y, arow)) {
                root.unpinKey(akey)
                return
              }
              root.startDragAt(m.x, m.y)
              return
            }
            var oat = root.outputAt(m.x, m.y)
            if (oat !== null && root.selectKey !== "") {
              root.commitLink(root.selectKey, oat)
            } else {
              root.selectKey = ""
            }
          }

          onReleased: (m) => {
            if (root.dragging) root.endDragAt(m.x, m.y)
          }
        }
      }
    }
  }
}
}