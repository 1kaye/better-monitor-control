#!/usr/bin/env python3
"""Zero-copy GPU-to-GPU Wayland OVERLAY output mirror for Umbriel."""
import atexit, ctypes, fcntl, json, mmap, os, select, signal, socket, struct, subprocess, sys, time

DRM_XR24, DRM_AR24 = 0x34325258, 0x34325241
GBM_USE_SCANOUT, GBM_USE_RENDERING = 1, 16
MOD_INVALID = (1 << 56) - 1
N_BUFS = 3


def wl_str(s):
    b = s.encode() + b"\0"
    return struct.pack("<I", len(b)) + b + b"\0" * ((-len(b)) & 3)


def fit_rect(sw, sh, xf, tw, th):
    ew, eh = (sh, sw) if (xf & 1) else (sw, sh)
    ew, eh, tw, th = max(1, ew), max(1, eh), max(1, tw), max(1, th)
    sr, tr = ew / eh, tw / th
    if abs(sr - tr) < 0.005:
        return 0, 0, tw, th, True
    if sr > tr:
        fw, fh = tw, max(1, min(th, int(tw / sr + 0.5)))
    else:
        fh, fw = th, max(1, min(tw, int(th * sr + 0.5)))
    return (tw - fw) // 2, (th - fh) // 2, fw, fh, False


class WlConn:
    def __init__(self):
        rt = os.environ.get("XDG_RUNTIME_DIR", "")
        disp = os.environ.get("WAYLAND_DISPLAY", "wayland-0")
        path = disp if os.path.isabs(disp) else os.path.join(rt, disp)
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(path)
        self.sock.setblocking(False)
        self.next_id = 2
        self.buf = bytearray()
        self.fds = []
        self.handlers = {1: self._on_display}
        self.dead = False

    def new_id(self, cb=None):
        oid = self.next_id
        self.next_id += 1
        if cb:
            self.handlers[oid] = cb
        return oid

    def send(self, oid, op, payload=b"", fds=()):
        msg = struct.pack("<II", oid, (len(payload) + 8) << 16 | op) + payload
        anc = [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack(f"<{len(fds)}i", *fds))] if fds else []
        while msg:
            try:
                sent = self.sock.sendmsg([msg], anc)
                msg, anc = msg[sent:], []
            except BlockingIOError:
                select.select([], [self.sock], [], 1.0)

    def _on_display(self, op, data):
        if op == 0:
            oid, code = struct.unpack_from("<II", data, 0)
            slen = struct.unpack_from("<I", data, 8)[0]
            msg = data[12 : 12 + slen - 1].decode(errors="replace")
            raise RuntimeError(f"Wayland protocol error obj={oid} code={code}: {msg}")
        elif op == 1:
            oid = struct.unpack_from("<I", data, 0)[0]
            self.handlers.pop(oid, None)

    def read_events(self):
        while True:
            try:
                data, anc, _, _ = self.sock.recvmsg(65536, socket.CMSG_SPACE(64 * 4))
            except BlockingIOError:
                break
            if not data:
                self.dead = True
                break
            self.buf.extend(data)
            for lvl, typ, cdata in anc:
                if lvl == socket.SOL_SOCKET and typ == socket.SCM_RIGHTS:
                    n = len(cdata) // 4
                    self.fds.extend(struct.unpack(f"<{n}i", cdata[: n * 4]))
        pos, n = 0, len(self.buf)
        while n - pos >= 8:
            oid, hdr = struct.unpack_from("<II", self.buf, pos)
            sz, op = hdr >> 16, hdr & 0xFFFF
            if n - pos < sz:
                break
            payload = bytes(self.buf[pos + 8 : pos + sz])
            pos += sz
            cb = self.handlers.get(oid)
            if cb:
                cb(op, payload)
        if pos:
            del self.buf[:pos]

    def roundtrip(self):
        done = [False]
        cb_id = self.new_id(lambda op, _: done.__setitem__(0, True))
        self.send(1, 0, struct.pack("<I", cb_id))
        while not done[0] and not self.dead:
            select.select([self.sock], [], [], 2.0)
            self.read_events()


class GbmHelper:
    def __init__(self, dev_t):
        self.lib = ctypes.CDLL("libgbm.so.1")
        self.fd = self._open_drm_node(dev_t)
        if self.fd < 0:
            raise OSError("No matching DRM node")
        L = self.lib
        L.gbm_create_device.argtypes = [ctypes.c_int]
        L.gbm_create_device.restype = ctypes.c_void_p
        L.gbm_device_destroy.argtypes = [ctypes.c_void_p]
        L.gbm_bo_create.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32]
        L.gbm_bo_create.restype = ctypes.c_void_p
        if hasattr(L, "gbm_bo_create_with_modifiers2"):
            L.gbm_bo_create_with_modifiers2.argtypes = [
                ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
                ctypes.POINTER(ctypes.c_uint64), ctypes.c_uint, ctypes.c_uint32,
            ]
            L.gbm_bo_create_with_modifiers2.restype = ctypes.c_void_p
        L.gbm_bo_destroy.argtypes = [ctypes.c_void_p]
        L.gbm_bo_get_plane_count.argtypes = [ctypes.c_void_p]
        L.gbm_bo_get_plane_count.restype = ctypes.c_int
        L.gbm_bo_get_fd.argtypes = [ctypes.c_void_p]
        L.gbm_bo_get_fd.restype = ctypes.c_int
        if hasattr(L, "gbm_bo_get_fd_for_plane"):
            L.gbm_bo_get_fd_for_plane.argtypes = [ctypes.c_void_p, ctypes.c_int]
            L.gbm_bo_get_fd_for_plane.restype = ctypes.c_int
        L.gbm_bo_get_stride_for_plane.argtypes = [ctypes.c_void_p, ctypes.c_int]
        L.gbm_bo_get_stride_for_plane.restype = ctypes.c_uint32
        L.gbm_bo_get_offset.argtypes = [ctypes.c_void_p, ctypes.c_int]
        L.gbm_bo_get_offset.restype = ctypes.c_uint32
        L.gbm_bo_get_modifier.argtypes = [ctypes.c_void_p]
        L.gbm_bo_get_modifier.restype = ctypes.c_uint64
        self.dev = L.gbm_create_device(self.fd)
        if not self.dev:
            os.close(self.fd)
            raise OSError("gbm_create_device failed")

    @staticmethod
    def _open_drm_node(dev_t):
        for pat in ("/dev/dri/renderD", "/dev/dri/card"):
            for i in range(256):
                p = f"{pat}{i}"
                try:
                    if os.stat(p).st_rdev == dev_t:
                        return os.open(p, os.O_RDWR | os.O_CLOEXEC)
                except OSError:
                    pass
        return -1

    def alloc(self, w, h, fmt, mods):
        L, bo = self.lib, None
        valid_mods = [m for m in mods if m != MOD_INVALID]
        if valid_mods and hasattr(L, "gbm_bo_create_with_modifiers2"):
            arr = (ctypes.c_uint64 * len(valid_mods))(*valid_mods)
            for flags in (GBM_USE_RENDERING | GBM_USE_SCANOUT, GBM_USE_RENDERING):
                bo = L.gbm_bo_create_with_modifiers2(self.dev, w, h, fmt, arr, len(valid_mods), flags)
                if bo:
                    break
        if not bo:
            for flags in (GBM_USE_RENDERING | GBM_USE_SCANOUT, GBM_USE_RENDERING):
                bo = L.gbm_bo_create(self.dev, w, h, fmt, flags)
                if bo:
                    break
        if not bo:
            return None
        nplanes = max(1, L.gbm_bo_get_plane_count(bo))
        mod = L.gbm_bo_get_modifier(bo)
        planes = []
        for idx in range(nplanes):
            pfd = L.gbm_bo_get_fd_for_plane(bo, idx) if hasattr(L, "gbm_bo_get_fd_for_plane") else L.gbm_bo_get_fd(bo)
            if pfd < 0:
                for pf, _, _ in planes:
                    os.close(pf)
                L.gbm_bo_destroy(bo)
                return None
            planes.append((pfd, L.gbm_bo_get_offset(bo, idx), L.gbm_bo_get_stride_for_plane(bo, idx)))
        return bo, mod, planes

    def free_bo(self, bo):
        if bo:
            self.lib.gbm_bo_destroy(bo)

    def close(self):
        if getattr(self, "dev", None):
            self.lib.gbm_device_destroy(self.dev)
            self.dev = None
        if getattr(self, "fd", -1) >= 0:
            os.close(self.fd)
            self.fd = -1


def run_umbriel(*args):
    try:
        return subprocess.run(["umbriel", *args], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2)
    except Exception:
        return None


def read_state(path):
    try:
        parts = open(path).read().strip().split("\t")
        if len(parts) >= 2 and parts[0].isdigit():
            t = [x for x in (parts[2].split(",") if len(parts) >= 3 else []) if x]
            return int(parts[0]), parts[1], t
    except OSError:
        pass
    return None, None, []


def stop_existing(state_path, extra_monitors=(), force_unset=False):
    pid, prev_src, prev_targets = read_state(state_path)
    clean_exit = False
    if pid and pid != os.getpid():
        try:
            cmd = open(f"/proc/{pid}/cmdline", "rb").read()
            if b"overlay_mirror.py" in cmd:
                os.kill(pid, signal.SIGTERM)
                for _ in range(50):
                    try:
                        st = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[0]
                        if st == "Z":
                            clean_exit = True
                            break
                        time.sleep(0.01)
                    except OSError:
                        clean_exit = True
                        break
        except OSError:
            pass
    if force_unset or not clean_exit:
        to_unset = set(prev_targets) | set(extra_monitors)
        if prev_src:
            to_unset.add(prev_src)
        for name in sorted(to_unset):
            run_umbriel("config", "unset", f"output.{name}.position")
    try:
        os.remove(state_path)
    except OSError:
        pass


class OverlayMirror:
    def __init__(self, source, targets, state_path):
        self.source, self.targets, self.state_path = source, list(targets), state_path
        self.running = True
        self.wl = WlConn()
        self.globals = {}
        self.outputs = {}  # wl_output oid -> {name, gname}
        self.gname_to_oid = {}
        self.surf_state = {}  # target -> dict
        self.buffers = []  # list of {wl_buf, bo, memfd, mm, pool}
        self.gbm = None
        self.gbm_dev_t = None
        self.session = None
        self.capture_src = None
        self.frame = None
        self.frame_xf = 0
        self.buf_idx = 0
        self.bw = self.bh = 0
        self.shm_fmts, self.dmabuf_fmts = [], {}
        self.dmabuf_dev = None
        self.need_realloc = False
        self.black_buf = None
        self.black_pool = None
        self.black_fd = -1
        self.sub_proc = None
        self.foreign_sig = {}
        self.last_focus_fix = 0.0
        self.isolated = []

    def cleanup(self):
        if self.sub_proc:
            try:
                self.sub_proc.terminate()
                self.sub_proc.wait(timeout=1)
            except Exception:
                pass
            self.sub_proc = None
        self._free_buffers()
        if self.gbm:
            self.gbm.close()
            self.gbm = None
        if self.black_fd >= 0:
            os.close(self.black_fd)
            self.black_fd = -1
        for t in self.isolated:
            run_umbriel("config", "unset", f"output.{t}.position")
        self.isolated = []
        run_umbriel("config", "unset", "input.cursor.follows_focus")
        cur_pid, _, _ = read_state(self.state_path)
        if cur_pid == os.getpid():
            try:
                os.remove(self.state_path)
            except OSError:
                pass

    def _bind_globals(self):
        reg = self.wl.new_id(self._on_registry)
        self.wl.send(1, 1, struct.pack("<I", reg))
        self.wl.roundtrip()
        self.wl.roundtrip()

    def _on_registry(self, op, data):
        if op == 0:
            name, slen = struct.unpack_from("<II", data, 0)
            iface = data[8 : 8 + slen - 1].decode()
            ver = struct.unpack_from("<I", data, 8 + ((slen + 3) & ~3))[0]
            want = {
                "wl_compositor": 6, "wl_shm": 1, "wl_subcompositor": 1, "wp_viewporter": 1,
                "zwlr_layer_shell_v1": 4, "zwp_linux_dmabuf_v1": 4,
                "ext_output_image_capture_source_manager_v1": 1,
                "ext_image_copy_capture_manager_v1": 1,
            }
            if iface in want and iface not in self.globals:
                oid = self.wl.new_id()
                self.wl.send(2, 0, struct.pack("<I", name) + wl_str(iface) + struct.pack("<II", min(ver, want[iface]), oid))
                self.globals[iface] = oid
            elif iface == "wl_output":
                oid = self.wl.new_id(lambda eop, ed, o=None: None)
                info = {"name": None, "gname": name}
                self.outputs[oid] = info
                self.gname_to_oid[name] = oid
                self.wl.handlers[oid] = lambda eop, ed, inf=info: self._on_output(inf, eop, ed)
                self.wl.send(2, 0, struct.pack("<I", name) + wl_str(iface) + struct.pack("<II", min(ver, 4), oid))
        elif op == 1:
            gname = struct.unpack_from("<I", data, 0)[0]
            oid = self.gname_to_oid.pop(gname, None)
            if oid and oid in self.outputs:
                oname = self.outputs.pop(oid)["name"]
                if oname == self.source:
                    self.running = False
                elif oname in self.surf_state:
                    self._destroy_target_surface(oname)
                    self.targets = [t for t in self.targets if t != oname]
                    if not self.targets:
                        self.running = False

    def _on_output(self, info, op, data):
        if op == 4:
            slen = struct.unpack_from("<I", data, 0)[0]
            info["name"] = data[4 : 4 + slen - 1].decode()

    def _find_output_oid(self, name):
        for oid, info in self.outputs.items():
            if info["name"] == name:
                return oid
        return None

    def _isolate_and_focus(self):
        # Pin source at its current position (prevents auto-layout snapping source next to isolated targets)
        # and place targets strictly disjoint from source and each other without touching config.toml.
        sx, sy, base = 0, 0, 0
        res = run_umbriel("outputs")
        if res and res.returncode == 0:
            cur = None
            for line in res.stdout.splitlines():
                if line and line[0] not in " \t":
                    cur = line.split()[0]
                elif cur == self.source and "Position:" in line:
                    nums = [int(x) for x in line.split("Position:")[1].replace(",", " ").split() if x.lstrip("-").isdigit()]
                    if len(nums) >= 2:
                        sx, sy = nums[0], nums[1]
                        if sx >= 8000 or sy >= 8000:
                            base = max(sx, sy) + 10000
        run_umbriel("config", "set", f"output.{self.source}.position", f"[{sx}, {sy}]")
        self.isolated.append(self.source)
        for idx, t in enumerate(self.targets, 1):
            off = base + 10000 * idx
            run_umbriel("config", "set", f"output.{t}.position", f"[{off}, {off}]")
            self.isolated.append(t)
        self._warp_focus_to_source(warp_cursor=True)

    def _warp_focus_to_source(self, warp_cursor=False):
        if warp_cursor:
            run_umbriel("config", "set", "input.cursor.follows_focus", "true")
        n_out = max(2, len(self.outputs) + 1)
        for _ in range(n_out):
            if self._is_source_focused():
                break
            run_umbriel("msg", "output-focus-next")
            time.sleep(0.02)
        if warp_cursor:
            run_umbriel("config", "unset", "input.cursor.follows_focus")

    def _is_source_focused(self):
        res = run_umbriel("outputs")
        if not res or res.returncode != 0:
            return True
        in_src = False
        for line in res.stdout.splitlines():
            if line and line[0] not in " \t":
                in_src = line.split()[0] == self.source
            elif in_src and "Focused:" in line:
                return "yes" in line
        return False

    def _create_empty_region(self):
        rid = self.wl.new_id()
        self.wl.send(self.globals["wl_compositor"], 1, struct.pack("<I", rid))
        return rid

    def _create_opaque_region(self, w, h):
        rid = self.wl.new_id()
        self.wl.send(self.globals["wl_compositor"], 1, struct.pack("<I", rid))
        self.wl.send(rid, 1, struct.pack("<iiii", 0, 0, w, h))
        return rid

    def _ensure_black_buf(self):
        if self.black_buf:
            return self.black_buf
        self.black_fd = os.memfd_create("bmc-black")
        os.ftruncate(self.black_fd, 4)
        os.pwrite(self.black_fd, b"\x00\x00\x00\xff", 0)
        self.black_pool = self.wl.new_id()
        self.wl.send(self.globals["wl_shm"], 0, struct.pack("<Ii", self.black_pool, 4), [self.black_fd])
        self.black_buf = self.wl.new_id()
        self.wl.send(self.black_pool, 0, struct.pack("<Iiiiii", self.black_buf, 0, 1, 1, 4, 1))
        return self.black_buf

    def _create_target_surface(self, target):
        self._destroy_target_surface(target)
        out_oid = self._find_output_oid(target)
        if not out_oid:
            return
        comp, lshell, vp_mgr = self.globals["wl_compositor"], self.globals["zwlr_layer_shell_v1"], self.globals["wp_viewporter"]
        surf = self.wl.new_id()
        self.wl.send(comp, 0, struct.pack("<I", surf))
        empty = self._create_empty_region()
        self.wl.send(surf, 5, struct.pack("<I", empty))  # set_input_region
        self.wl.send(empty, 0)  # destroy region
        vp = self.wl.new_id()
        self.wl.send(vp_mgr, 1, struct.pack("<II", vp, surf))
        st = {"surf": surf, "vp": vp, "ls": None, "w": 0, "h": 0, "configured": False, "sub": None, "sub_surf": None, "sub_vp": None}
        ls = self.wl.new_id(lambda op, d, s=st, t=target: self._on_layer_surface(t, s, op, d))
        st["ls"] = ls
        self.wl.send(lshell, 0, struct.pack("<IIII", ls, surf, out_oid, 3) + wl_str("bmc-mirror"))
        self.wl.send(ls, 0, struct.pack("<II", 0, 0))      # set_size(0, 0)
        self.wl.send(ls, 1, struct.pack("<I", 15))        # set_anchor(T|B|L|R)
        self.wl.send(ls, 2, struct.pack("<i", -1))        # set_exclusive_zone(-1)
        self.wl.send(ls, 4, struct.pack("<I", 0))         # set_keyboard_interactivity(0)
        self.wl.send(surf, 6)                             # commit
        self.surf_state[target] = st

    def _destroy_subsurface(self, st):
        if st["sub_vp"]:
            self.wl.send(st["sub_vp"], 0)
        if st["sub"]:
            self.wl.send(st["sub"], 0)
        if st["sub_surf"]:
            self.wl.send(st["sub_surf"], 0)
        st["sub"] = st["sub_surf"] = st["sub_vp"] = None

    def _destroy_target_surface(self, target):
        st = self.surf_state.pop(target, None)
        if not st:
            return
        self._destroy_subsurface(st)
        for key, op in (("ls", 7), ("vp", 0), ("surf", 0)):
            if st.get(key):
                self.wl.send(st[key], op)

    def _on_layer_surface(self, target, st, op, data):
        if op == 0:
            serial, w, h = struct.unpack_from("<III", data, 0)
            self.wl.send(st["ls"], 6, struct.pack("<I", serial))
            st["w"], st["h"], st["configured"] = w, h, True
        elif op == 1:
            if target in self.targets and self._find_output_oid(target):
                self._create_target_surface(target)

    def _free_buffers(self):
        for b in self.buffers:
            if b.get("wl_buf"):
                self.wl.send(b["wl_buf"], 0)
            if b.get("pool"):
                self.wl.send(b["pool"], 1)
            if b.get("bo") and self.gbm:
                self.gbm.free_bo(b["bo"])
            if b.get("fd", -1) >= 0:
                os.close(b["fd"])
        self.buffers = []

    def _alloc_buffers(self):
        self._free_buffers()
        if self.bw <= 0 or self.bh <= 0:
            return False
        # Prefer zero-copy DMA-BUF via libgbm (enables hardware Direct Scanout).
        if "zwp_linux_dmabuf_v1" in self.globals and self.dmabuf_dev and self.dmabuf_fmts:
            try:
                dev_t = struct.unpack("<Q", self.dmabuf_dev[:8])[0]
                if not self.gbm or self.gbm_dev_t != dev_t:
                    if self.gbm:
                        self.gbm.close()
                    self.gbm = GbmHelper(dev_t)
                    self.gbm_dev_t = dev_t
                fmt = next((f for f in (DRM_XR24, DRM_AR24) if f in self.dmabuf_fmts), next(iter(self.dmabuf_fmts)))
                mods = self.dmabuf_fmts[fmt]
                dmabuf = self.globals["zwp_linux_dmabuf_v1"]
                allocs = []
                for _ in range(N_BUFS):
                    res = self.gbm.alloc(self.bw, self.bh, fmt, mods)
                    if not res:
                        raise OSError("gbm_bo_create failed")
                    bo, mod, planes = res
                    params = self.wl.new_id()
                    self.wl.send(dmabuf, 1, struct.pack("<I", params))
                    for idx, (pfd, off, stride) in enumerate(planes):
                        self.wl.send(params, 1, struct.pack("<IIIII", idx, off, stride, (mod >> 32) & 0xFFFFFFFF, mod & 0xFFFFFFFF), [pfd])
                        os.close(pfd)
                    wbuf = self.wl.new_id()
                    self.wl.send(params, 3, struct.pack("<IiiII", wbuf, self.bw, self.bh, fmt, 0))
                    self.wl.send(params, 0)
                    allocs.append({"wl_buf": wbuf, "bo": bo})
                self.buffers = allocs
                self.buf_idx = 0
                return True
            except Exception:
                self._free_buffers()
        # Automatic wl_shm fallback (zero external dependencies).
        shm = self.globals.get("wl_shm")
        if not shm:
            return False
        fmt = 1 if (1 in self.shm_fmts or not self.shm_fmts) else self.shm_fmts[0]
        stride = self.bw * 4
        size = stride * self.bh
        for _ in range(N_BUFS):
            fd = os.memfd_create("bmc-shm")
            os.ftruncate(fd, size)
            pool = self.wl.new_id()
            self.wl.send(shm, 0, struct.pack("<Ii", pool, size), [fd])
            wbuf = self.wl.new_id()
            self.wl.send(pool, 0, struct.pack("<Iiiiii", wbuf, 0, self.bw, self.bh, stride, fmt))
            self.buffers.append({"wl_buf": wbuf, "pool": pool, "fd": fd})
        self.buf_idx = 0
        return True

    def _start_session(self):
        if self.frame:
            self.wl.send(self.frame, 0)
            self.frame = None
        if self.session:
            self.wl.send(self.session, 1)
            self.session = None
        if self.capture_src:
            self.wl.send(self.capture_src, 0)
            self.capture_src = None
        src_oid = self._find_output_oid(self.source)
        if not src_oid:
            self.running = False
            return
        self.shm_fmts, self.dmabuf_fmts, self.dmabuf_dev = [], {}, None
        self.capture_src = self.wl.new_id()
        self.wl.send(self.globals["ext_output_image_capture_source_manager_v1"], 0, struct.pack("<II", self.capture_src, src_oid))
        self.session = self.wl.new_id(self._on_session)
        self.wl.send(self.globals["ext_image_copy_capture_manager_v1"], 0, struct.pack("<III", self.session, self.capture_src, 1))

    def _on_session(self, op, data):
        if op == 0:
            self.bw, self.bh = struct.unpack_from("<II", data, 0)
        elif op == 1:
            self.shm_fmts.append(struct.unpack_from("<I", data, 0)[0])
        elif op == 2:
            alen = struct.unpack_from("<I", data, 0)[0]
            self.dmabuf_dev = data[4 : 4 + alen]
        elif op == 3:
            fmt, alen = struct.unpack_from("<II", data, 0)
            cnt = alen // 8
            self.dmabuf_fmts[fmt] = list(struct.unpack_from(f"<{cnt}Q", data, 8))
        elif op == 4:
            self.need_realloc = True
            if not self.frame:
                self._maybe_capture()
        elif op == 5:
            if self._find_output_oid(self.source):
                self._start_session()
            else:
                self.running = False

    def _maybe_capture(self):
        if not self.session or self.frame or not self.running:
            return
        if self.need_realloc or not self.buffers:
            self.need_realloc = False
            if not self._alloc_buffers():
                return
        self.frame_xf = 0
        self.frame = self.wl.new_id(self._on_frame)
        self.wl.send(self.session, 0, struct.pack("<I", self.frame))
        buf = self.buffers[self.buf_idx]["wl_buf"]
        self.wl.send(self.frame, 1, struct.pack("<I", buf))
        self.wl.send(self.frame, 2, struct.pack("<iiii", 0, 0, self.bw, self.bh))
        self.wl.send(self.frame, 3)

    def _present_buffer(self, wbuf, xf):
        for st in self.surf_state.values():
            if not st["configured"] or st["w"] <= 0 or st["h"] <= 0:
                continue
            tw, th = st["w"], st["h"]
            ox, oy, fw, fh, direct = fit_rect(self.bw, self.bh, xf, tw, th)
            if direct:
                self._destroy_subsurface(st)
                surf = st["surf"]
                self.wl.send(surf, 1, struct.pack("<Iii", wbuf, 0, 0))
                self.wl.send(surf, 7, struct.pack("<i", xf))
                self.wl.send(st["vp"], 2, struct.pack("<ii", tw, th))
                opq = self._create_opaque_region(tw, th)
                self.wl.send(surf, 4, struct.pack("<I", opq))
                self.wl.send(opq, 0)
                self.wl.send(surf, 9, struct.pack("<iiii", 0, 0, self.bw, self.bh))
                self.wl.send(surf, 6)
            else:
                # Letterbox: opaque black parent + centered sync subsurface.
                if not st["sub"]:
                    comp = self.globals["wl_compositor"]
                    ssurf = self.wl.new_id()
                    self.wl.send(comp, 0, struct.pack("<I", ssurf))
                    empty = self._create_empty_region()
                    self.wl.send(ssurf, 5, struct.pack("<I", empty))
                    self.wl.send(empty, 0)
                    sub = self.wl.new_id()
                    self.wl.send(self.globals["wl_subcompositor"], 1, struct.pack("<III", sub, ssurf, st["surf"]))
                    self.wl.send(sub, 4)  # set_sync
                    svp = self.wl.new_id()
                    self.wl.send(self.globals["wp_viewporter"], 1, struct.pack("<II", svp, ssurf))
                    st["sub"], st["sub_surf"], st["sub_vp"] = sub, ssurf, svp
                psurf = st["surf"]
                self.wl.send(psurf, 1, struct.pack("<Iii", self._ensure_black_buf(), 0, 0))
                self.wl.send(st["vp"], 2, struct.pack("<ii", tw, th))
                opq = self._create_opaque_region(tw, th)
                self.wl.send(psurf, 4, struct.pack("<I", opq))
                self.wl.send(opq, 0)
                self.wl.send(psurf, 9, struct.pack("<iiii", 0, 0, 1, 1))
                ssurf = st["sub_surf"]
                self.wl.send(st["sub"], 1, struct.pack("<ii", ox, oy))
                self.wl.send(ssurf, 1, struct.pack("<Iii", wbuf, 0, 0))
                self.wl.send(ssurf, 7, struct.pack("<i", xf))
                self.wl.send(st["sub_vp"], 2, struct.pack("<ii", fw, fh))
                sopq = self._create_opaque_region(fw, fh)
                self.wl.send(ssurf, 4, struct.pack("<I", sopq))
                self.wl.send(sopq, 0)
                self.wl.send(ssurf, 9, struct.pack("<iiii", 0, 0, self.bw, self.bh))
                self.wl.send(ssurf, 6)
                self.wl.send(psurf, 6)

    def _on_frame(self, op, data):
        if op == 0:
            self.frame_xf = struct.unpack_from("<I", data, 0)[0]
        elif op == 3:
            self.wl.send(self.frame, 0)
            self.frame = None
            self._present_buffer(self.buffers[self.buf_idx]["wl_buf"], self.frame_xf)
            self.buf_idx = (self.buf_idx + 1) % len(self.buffers)
            self._maybe_capture()
        elif op == 4:
            reason = struct.unpack_from("<I", data, 0)[0]
            self.wl.send(self.frame, 0)
            self.frame = None
            if reason == 1:
                self.need_realloc = True
                self._maybe_capture()
            elif reason == 2:
                if self._find_output_oid(self.source):
                    self._start_session()
                else:
                    self.running = False
            else:
                self._maybe_capture()

    def _on_umbriel_event(self, kind, data):
        if kind == "outputs":
            enabled = {o["name"]: o for o in data if o.get("enabled")}
            if self.source not in enabled or not any(t in enabled for t in self.targets):
                self.running = False
                return
            if any(enabled.get(t, {}).get("focused") for t in self.targets):
                self._warp_focus_to_source(warp_cursor=False)
        elif kind == "layers":
            for t in self.targets:
                foreign = tuple(sorted(
                    (l.get("namespace") or "", l.get("id", 0))
                    for l in data
                    if l.get("output") == t and l.get("layer") == "overlay" and l.get("namespace") != "bmc-mirror"
                ))
                if foreign and foreign != self.foreign_sig.get(t):
                    self.foreign_sig[t] = foreign
                    self._create_target_surface(t)
                elif not foreign:
                    self.foreign_sig.pop(t, None)

    def run(self):
        self._bind_globals()
        req = ("wl_compositor", "zwlr_layer_shell_v1", "wp_viewporter",
               "ext_output_image_capture_source_manager_v1", "ext_image_copy_capture_manager_v1")
        for g in req:
            if g not in self.globals:
                raise RuntimeError(f"Missing required Wayland global: {g}")
        if not self._find_output_oid(self.source):
            raise RuntimeError(f"Source output not found: {self.source}")
        self.targets = [t for t in self.targets if t != self.source and self._find_output_oid(t)]
        if not self.targets:
            raise RuntimeError("No valid target outputs")
        os.makedirs(os.path.dirname(self.state_path) or ".", exist_ok=True)
        tmp = self.state_path + ".tmp"
        with open(tmp, "w") as f:
            f.write(f"{os.getpid()}\t{self.source}\t{','.join(self.targets)}\n")
        os.replace(tmp, self.state_path)
        self._isolate_and_focus()
        for t in self.targets:
            self._create_target_surface(t)
        self.wl.roundtrip()
        self._start_session()
        self.sub_proc = subprocess.Popen(
            ["umbriel", "subscribe", "outputs,layers"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
        )
        sub_fd = self.sub_proc.stdout.fileno()
        fcntl.fcntl(sub_fd, fcntl.F_SETFL, fcntl.fcntl(sub_fd, fcntl.F_GETFL) | os.O_NONBLOCK)
        poller = select.poll()
        wl_fd = self.wl.sock.fileno()
        poller.register(wl_fd, select.POLLIN)
        poller.register(sub_fd, select.POLLIN)
        sub_buf = b""
        while self.running and not self.wl.dead:
            for fd, ev in poller.poll(1000):
                if fd == wl_fd:
                    self.wl.read_events()
                elif fd == sub_fd:
                    try:
                        chunk = os.read(sub_fd, 65536)
                    except BlockingIOError:
                        chunk = b""
                    if not chunk:
                        poller.unregister(sub_fd)
                        continue
                    sub_buf += chunk
                    latest = {}
                    while b"\n" in sub_buf:
                        line, sub_buf = sub_buf.split(b"\n", 1)
                        try:
                            parsed = json.loads(line.decode(errors="replace"))
                            k = parsed.get("event")
                            if k:
                                latest[k] = parsed.get("data") or []
                        except ValueError:
                            pass
                    for k, d in latest.items():
                        self._on_umbriel_event(k, d)


def main():
    args = sys.argv[1:]
    state_path = os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "bmc-mirror.state")
    stop_mode = False
    pos = []
    i = 0
    while i < len(args):
        if args[i] == "--state" and i + 1 < len(args):
            state_path, i = args[i + 1], i + 2
        elif args[i] == "--stop":
            stop_mode, i = True, i + 1
        else:
            pos.append(args[i])
            i += 1
    if stop_mode:
        stop_existing(state_path, pos, force_unset=True)
        return
    if len(pos) < 2:
        sys.exit("Usage: overlay_mirror.py [--state PATH] <source> <target1> [target2...] | --stop [--state PATH] [monitors...]")
    stop_existing(state_path)
    app = OverlayMirror(pos[0], pos[1:], state_path)
    atexit.register(app.cleanup)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
    try:
        app.run()
    finally:
        app.cleanup()


if __name__ == "__main__":
    main()
