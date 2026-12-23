// Mướp Agents: cầu nối cửa sổ cho GNOME Shell.
// Xuất D-Bus `vn.muop.WindowBridge` trên session bus để server liệt kê cửa sổ
// (id Meta.Window, tiêu đề, app, pid, khung), nâng cửa sổ và nhận tín hiệu đóng/đổi cỡ.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const BUS_NAME = 'vn.muop.WindowBridge';
const OBJECT_PATH = '/vn/muop/WindowBridge';
const VERSION = 2;

const IFACE_XML = `
<node>
  <interface name="vn.muop.WindowBridge">
    <method name="ListWindows">
      <arg type="s" direction="out" name="json"/>
    </method>
    <method name="Activate">
      <arg type="t" direction="in" name="id"/>
      <arg type="b" direction="out" name="ok"/>
    </method>
    <method name="ActivateIfNeeded">
      <arg type="t" direction="in" name="id"/>
      <arg type="b" direction="out" name="raised"/>
    </method>
    <signal name="WindowClosed">
      <arg type="t" name="id"/>
    </signal>
    <signal name="WindowResized">
      <arg type="t" name="id"/>
      <arg type="i" name="width"/>
      <arg type="i" name="height"/>
    </signal>
    <property name="Version" type="u" access="read"/>
  </interface>
</node>`;

function isCapturable(win) {
    if (!win || win.is_override_redirect() || win.skip_taskbar)
        return false;
    return win.get_window_type() === Meta.WindowType.NORMAL;
}

function describe(win) {
    const r = win.get_frame_rect();
    const b = win.get_buffer_rect();
    return {
        id: win.get_id(),
        title: win.get_title() ?? '',
        app: win.get_wm_class() ?? '',
        pid: win.get_pid(),
        x: r.x,
        y: r.y,
        w: r.width,
        h: r.height,
        // Vùng đệm (gồm bóng đổ): khung nằm lệch so với góc trên trái của stream.
        bx: b.x,
        by: b.y,
        bw: b.width,
        bh: b.height,
        focused: win.has_focus(),
        minimized: win.minimized,
    };
}

export default class MuopWindowsExtension extends Extension {
    enable() {
        this._tracked = new Map(); // Meta.Window -> [handler ids]
        this._exported = Gio.DBusExportedObject.wrapJSObject(IFACE_XML, this);
        this._ownId = Gio.bus_own_name(
            Gio.BusType.SESSION,
            BUS_NAME,
            Gio.BusNameOwnerFlags.NONE,
            connection => {
                this._exported.export(connection, OBJECT_PATH);
            },
            null,
            null);

        for (const actor of global.get_window_actors())
            this._track(actor.meta_window);
        this._createdId = global.display.connect('window-created',
            (_display, win) => this._track(win));
    }

    disable() {
        if (this._createdId) {
            global.display.disconnect(this._createdId);
            this._createdId = null;
        }
        for (const [win, ids] of this._tracked ?? []) {
            for (const id of ids)
                win.disconnect(id);
        }
        this._tracked = null;
        if (this._exported) {
            this._exported.unexport();
            this._exported = null;
        }
        if (this._ownId) {
            Gio.bus_unown_name(this._ownId);
            this._ownId = null;
        }
    }

    _track(win) {
        if (!isCapturable(win) || this._tracked.has(win))
            return;
        const id = win.get_id();
        const ids = [
            win.connect('unmanaged', () => {
                this._tracked?.delete(win);
                this._emit('WindowClosed', '(t)', [id]);
            }),
            win.connect('size-changed', () => {
                const r = win.get_frame_rect();
                this._emit('WindowResized', '(tii)', [id, r.width, r.height]);
            }),
        ];
        this._tracked.set(win, ids);
    }

    _emit(name, signature, args) {
        try {
            this._exported?.emit_signal(name, new GLib.Variant(signature, args));
        } catch (e) {
            console.error(`muop-windows: không phát được ${name}: ${e}`);
        }
    }

    _find(id) {
        for (const actor of global.get_window_actors()) {
            const win = actor.meta_window;
            if (win.get_id() === id)
                return win;
        }
        return null;
    }

    // --- D-Bus ---
    get Version() {
        return VERSION;
    }

    ListWindows() {
        const list = global.get_window_actors()
            .map(actor => actor.meta_window)
            .filter(isCapturable)
            .map(describe);
        return JSON.stringify(list);
    }

    // Chỉ nâng cửa sổ khi nó chưa được focus (hoặc đang thu nhỏ): tránh giành focus của người dùng không cần thiết.
    ActivateIfNeeded(id) {
        const win = this._find(id);
        if (!win)
            return false;
        if (win.has_focus() && !win.minimized)
            return false;
        if (win.minimized)
            win.unminimize();
        win.activate(global.get_current_time());
        return true;
    }

    Activate(id) {
        const win = this._find(id);
        if (!win)
            return false;
        if (win.minimized)
            win.unminimize();
        win.activate(global.get_current_time());
        return true;
    }
}
