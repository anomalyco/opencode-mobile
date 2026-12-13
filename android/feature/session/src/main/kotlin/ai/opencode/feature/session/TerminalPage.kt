package ai.opencode.feature.session

import ai.opencode.core.ui.OpenCodeColors
import androidx.compose.ui.graphics.Color
import org.json.JSONObject
import kotlin.math.roundToInt

// Only the local request handler serves this page and its assets.
internal const val TERMINAL_ORIGIN = "https://appassets.androidplatform.net"

internal val TERMINAL_PAGE = """
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; font-src 'self'">
<link rel="stylesheet" href="/terminal/xterm.css">
<style>
@font-face { font-family: 'OpenMono'; src: url('/fonts/openmono_regular.ttf'); font-weight: 400; }
@font-face { font-family: 'OpenMono'; src: url('/fonts/openmono_bold.ttf'); font-weight: 700; }
html, body { margin: 0; padding: 0; height: 100%; overflow: hidden; background: transparent; }
#pan { position: absolute; inset: 0; overflow: auto; overscroll-behavior: none; scrollbar-width: none; }
#pan::-webkit-scrollbar { display: none; }
#term { display: inline-block; vertical-align: top; }
.xterm .xterm-viewport { scrollbar-width: none; }
.xterm .xterm-viewport::-webkit-scrollbar { display: none; }
.xterm-helper-textarea { display: none !important; }
</style>
<script src="/terminal/xterm.js"></script>
</head>
<body>
<div id="pan"><div id="term"></div></div>
<script>
(function () {
  var term = null, queue = [], pending = 0;
  var pan = document.getElementById('pan');
  function decode(b64) {
    var s = atob(b64), a = new Uint8Array(s.length);
    for (var i = 0; i < s.length; i++) a[i] = s.charCodeAt(i);
    return a;
  }
  function write(b64) {
    var data = decode(b64);
    pending += data.length;
    term.write(data, function () { pending -= data.length; followCursor(); });
  }
  // A desktop grid may have many empty lines below the prompt.
  function followCursor() {
    if (!term || term.buffer.active.viewportY !== term.buffer.active.baseY) return;
    var height = document.querySelector('.xterm-screen').clientHeight / term.rows;
    var lines = Math.max(1, Math.floor(pan.clientHeight / height));
    var top = term.buffer.active.cursorY - lines + 1;
    pan.scrollTop = Math.max(0, top * height);
  }
  function apply(op) {
    if (op.t === 'w') { write(op.d); return; }
    if (op.x) { term.write('\x1bc'); pan.scrollLeft = 0; }
    if (term.cols !== op.c || term.rows !== op.r) term.resize(op.c, op.r);
    if (op.d) write(op.d);
    if (!op.d) followCursor();
  }
  function open(cfg) {
    term = new Terminal({
      fontFamily: "'OpenMono', monospace", fontSize: cfg.fontSize, theme: cfg.theme,
      scrollback: 5000, disableStdin: true, cursorInactiveStyle: cfg.cursor,
      rescaleOverlappingGlyphs: true
    });
    term.open(document.getElementById('term'));
    var ops = queue; queue = [];
    for (var i = 0; i < ops.length; i++) apply(ops[i]);
  }
  window.addEventListener('resize', followCursor);
  window.T = {
    init: function (cfg) {
      document.body.style.background = cfg.theme.background;
      var faces = [document.fonts.load(cfg.fontSize + "px 'OpenMono'"), document.fonts.load('bold ' + cfg.fontSize + "px 'OpenMono'")];
      Promise.all(faces).catch(function () {}).then(function () { open(cfg); });
      return 0;
    },
    options: function (cfg) {
      document.body.style.background = cfg.theme.background;
      if (!term) return 0;
      if (term.options.fontSize !== cfg.fontSize) term.options.fontSize = cfg.fontSize;
      term.options.theme = cfg.theme;
      term.options.cursorInactiveStyle = cfg.cursor;
      return 0;
    },
    run: function (ops) {
      if (!term) { for (var i = 0; i < ops.length; i++) queue.push(ops[i]); }
      else { for (var j = 0; j < ops.length; j++) apply(ops[j]); }
      return T.state();
    },
    state: function () {
      if (!term) return '0,0,1';
      var m = term.modes;
      return (m.applicationCursorKeysMode ? 1 : 0) + ',' + (m.bracketedPasteMode ? 1 : 0) + ',' + pending;
    },
    cell: function () {
      if (!term) return null;
      try {
        var c = term._core._renderService.dimensions.css.cell;
        if (c.width > 0 && c.height > 0) return c.width + ',' + c.height;
      } catch (e) {}
      return null;
    }
  };
})();
</script>
</body>
</html>
"""

internal fun terminalTheme(colors: OpenCodeColors): JSONObject {
    val ansi = if (colors.isDark) DARK_ANSI else LIGHT_ANSI
    val theme = JSONObject()
    theme.put("background", colors.canvas.css())
    theme.put("foreground", colors.text.css())
    theme.put("cursor", colors.text.css())
    theme.put("cursorAccent", colors.canvas.css())
    theme.put("selectionBackground", colors.accent.copy(alpha = 0.3f).css())
    val names = listOf(
        "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white",
        "brightBlack", "brightRed", "brightGreen", "brightYellow", "brightBlue", "brightMagenta", "brightCyan", "brightWhite",
    )
    for (index in names.indices) {
        theme.put(names[index], ansi[index])
    }
    return theme
}

private val DARK_ANSI = listOf(
    "#000000", "#cd3131", "#0dbc79", "#e5e510", "#2472c8", "#bc3fbc", "#11a8cd", "#e5e5e5",
    "#666666", "#f14c4c", "#23d18b", "#f5f543", "#3b8eea", "#d670d6", "#29b8db", "#ffffff",
)

private val LIGHT_ANSI = listOf(
    "#000000", "#cd3131", "#107c10", "#806c04", "#0451a5", "#bc05bc", "#0598bc", "#555555",
    "#666666", "#cd3131", "#107c10", "#806c04", "#0451a5", "#bc05bc", "#0598bc", "#a5a5a5",
)

private fun Color.css(): String {
    val r = (red * 255).roundToInt()
    val g = (green * 255).roundToInt()
    val b = (blue * 255).roundToInt()
    return "rgba($r,$g,$b,$alpha)"
}
