#!/usr/bin/env bash
# Checks that the installed GNOME Shell still has everything the GNOME 45+
# extension (extension/gnome-45) relies on: its version in metadata.json, the
# Mutter (Meta) API, and the shell's own JavaScript internals the extension
# hooks into. Where GNOME changed an API (45-46 vs 47+), the form this GNOME
# has must be one the extension's code uses. Needs gnome-shell and gjs; runs without a session.
#
#   tools/check-gnome-api.sh
set -euo pipefail
cd "$(dirname "$0")/.."

major=$(gnome-shell --version | sed -E 's/[^0-9]*([0-9]+).*/\1/')
echo "GNOME Shell $major"
if (( major < 45 )); then
  echo "GNOME $major uses extension/gnome-42; nothing to check here"
  exit 0
fi

fail=0
grep -q "\"$major\"" extension/gnome-45/metadata.json ||
  { echo "FAIL   metadata.json does not list shell-version \"$major\" (GNOME will refuse the extension)"; fail=1; }

# Mutter's introspection data and the shell's JavaScript (compiled into libshell).
typelib=$(ls /usr/lib/*/mutter-*/Meta-*.typelib 2>/dev/null | sort -V | tail -1)
libshell=$(ls /usr/lib/gnome-shell/libshell-*.so 2>/dev/null | sort -V | tail -1)
[[ -n "$typelib" && -n "$libshell" ]] || { echo "FAIL   Mutter typelib or libshell not found"; exit 1; }
js=$(mktemp -d)
trap 'rm -rf "$js"' EXIT
for f in screenShield unlockDialog background layout overview overviewControls workspacesView windowManager shellDBus; do
  gresource extract "$libshell" "/org/gnome/shell/ui/$f.js" > "$js/$f.js"
done

ver=$(basename "$typelib" .typelib); ver=${ver#Meta-}
gjs -c "
imports.gi.versions.Meta = '$ver';
imports.gi.versions.Clutter = '$ver';
const GIRepository = imports.gi.GIRepository;
// GIRepository 3 (GNOME 49+): a method of the default repository; 2: a static function.
if (GIRepository.Repository.dup_default)
    GIRepository.Repository.dup_default().prepend_search_path('$(dirname "$typelib")');
else
    GIRepository.Repository.prepend_search_path('$(dirname "$typelib")');
const {Meta, GLib, GObject} = imports.gi;
const read = f => new TextDecoder().decode(GLib.file_get_contents('$js/' + f + '.js')[1]);
let failed = false;
const check = (what, ok) => { print((ok ? 'ok     ' : 'FAIL   ') + what); failed ||= !ok; };
const fn = (obj, name) => typeof obj?.[name] === 'function';
const method = (file, name) => new RegExp('^\\\\s+(async\\\\s+)?' + name + '\\\\(', 'm').test(read(file));
const field = (file, name) => read(file).includes('this.' + name + ' =');
const ext = new TextDecoder().decode(GLib.file_get_contents('extension/gnome-45/extension.js')[1]);
const uses = text => ext.includes(text);

// Mutter API: where it changed, the form present must be one the extension uses.
check('Meta.is_wayland_compositor, or the extension copes without it',
    fn(Meta, 'is_wayland_compositor') || uses('Meta.is_wayland_compositor ?'));
check('launching the renderer: WaylandClient.new_subprocess + get_subprocess, or new + spawnv',
    (fn(Meta.WaylandClient, 'new_subprocess') && fn(Meta.WaylandClient.prototype, 'get_subprocess') && uses('WaylandClient.new_subprocess(')) ||
    (fn(Meta.WaylandClient, 'new') && fn(Meta.WaylandClient.prototype, 'spawnv') && uses('WaylandClient.new(')));
check('WaylandClient.owns_window', fn(Meta.WaylandClient.prototype, 'owns_window'));
check('hide_from_window_list / show_in_window_list, on Meta.Window or WaylandClient',
    ['hide_from_window_list', 'show_in_window_list'].every(n =>
        (fn(Meta.Window.prototype, n) && uses('window.' + n + '()')) || (fn(Meta.WaylandClient.prototype, n) && uses('_client?.' + n + '('))));
for (const n of ['minimize', 'stick', 'move_to_monitor', 'get_frame_rect', 'showing_on_its_workspace', 'is_override_redirect',
    'get_wm_class', 'get_pid', 'get_window_type', 'is_on_all_workspaces', 'get_workspace', 'get_compositor_private', 'get_title'])
    check('Meta.Window.' + n, fn(Meta.Window.prototype, n));
for (const n of ['add_idle_watch', 'add_user_active_watch', 'remove_watch', 'get_idletime'])
    check('Meta.IdleMonitor.' + n, fn(Meta.IdleMonitor.prototype, n));
for (const n of ['get_core_idle_monitor', 'get_monitor_manager'])
    check('Meta.Backend.' + n, fn(Meta.Backend.prototype, n));
check('Meta.MonitorManager.get_monitor_for_connector', fn(Meta.MonitorManager.prototype, 'get_monitor_for_connector'));
for (const s of ['window-created', 'restacked', 'in-fullscreen-changed', 'workareas-changed'])
    check('Meta.Display signal ' + s, GObject.signal_lookup(s, Meta.Display) > 0);

// The shell's JavaScript internals the extension hooks into.
check('BackgroundManager._createBackgroundActor, _container', method('background', '_createBackgroundActor') && field('background', '_container'));
check('LayoutManager._updateBackgrounds', method('layout', '_updateBackgrounds'));
check('UnlockDialog._updateBackgrounds, _updateBackgroundEffects, _backgroundGroup',
    method('unlockDialog', '_updateBackgrounds') && method('unlockDialog', '_updateBackgroundEffects') && field('unlockDialog', '_backgroundGroup'));
check('unlock dialog backgrounds: screen-shield-background with a blur effect named blur',
    read('unlockDialog').includes(\"'screen-shield-background'\") && read('unlockDialog').includes(\"name: 'blur'\"));
check('ScreenShield._activateFade, _shortLightbox, _dialog',
    method('screenShield', '_activateFade') && field('screenShield', '_shortLightbox') && field('screenShield', '_dialog'));
check('ScreenShield: _completeLockScreenShown or _setActive',
    (method('screenShield', '_completeLockScreenShown') && uses('this._completeLockScreenShown()')) ||
    (method('screenShield', '_setActive') && uses('this._setActive(true)')));
check('ScreenShield._screenSaverDBus with _dbusImpl', field('screenShield', '_screenSaverDBus') && field('shellDBus', '_dbusImpl'));
check('Overview._overview, ControlsManager._workspacesDisplay, _updateWorkspacesViews',
    field('overview', '_overview') && field('overviewControls', '_workspacesDisplay') && method('workspacesView', '_updateWorkspacesViews'));
check('WindowManager.skipNextEffect', method('windowManager', 'skipNextEffect'));
if (failed)
    imports.system.exit(1);
" || fail=1

exit $fail
