"""Read-only Core Audio checks and Disk Arbitration for standalone jobs."""

import ctypes as c
import errno
import os
import sys
import threading
from contextlib import ExitStack, contextmanager
from functools import cache
from queue import Empty, SimpleQueue


LOGIC_BUNDLE_IDS = {"com.apple.logic10", "com.apple.mobilelogic"}
UTF8 = 0x08000100  # kCFStringEncodingUTF8


def _framework(name):
    return c.CDLL(f"/System/Library/Frameworks/{name}.framework/{name}")


def _function(library, name, result, *args):
    function = getattr(library, name)
    function.restype = result
    function.argtypes = args
    return function


def _string_bytes(get_string, value):
    buffer = c.create_string_buffer(256)
    return buffer.value if get_string(value, buffer, len(buffer), UTF8) else None


class _ResourceUsageV4(c.Structure):
    # rusage_info_v4 from sys/resource.h. Keep the full layout for libproc.
    _fields_ = [
        ("uuid", c.c_uint8 * 16),
        ("before_footprint", c.c_uint64 * 7),
        ("footprint", c.c_uint64),
        ("before_peak", c.c_uint64 * 20),
        ("peak", c.c_uint64),
        ("after_peak", c.c_uint64 * 6),
    ]


@cache
def _rusage():
    return _function(c.CDLL("/usr/lib/libproc.dylib", use_errno=True), "proc_pid_rusage",
                     c.c_int, c.c_int, c.c_int, c.c_void_p)


def footprint(pid):
    """Return current and lifetime-peak physical footprint in bytes, including IOKit charges."""
    usage = _ResourceUsageV4()
    if _rusage()(pid, 4, c.byref(usage)) == -1:  # RUSAGE_INFO_V4
        code = c.get_errno()
        if code == errno.ESRCH:
            return None
        raise OSError(code, os.strerror(code))
    return usage.footprint, max(usage.footprint, usage.peak)


@cache
def _pressure_sysctl():
    return _function(c.CDLL(None, use_errno=True), "sysctlbyname", c.c_int, c.c_char_p,
                     c.c_void_p, c.POINTER(c.c_size_t), c.c_void_p, c.c_size_t)


def memory_pressure():
    level = c.c_int()
    size = c.c_size_t(c.sizeof(level))
    if _pressure_sysctl()(b"kern.memorystatus_vm_pressure_level", c.byref(level), c.byref(size), None, 0):
        code = c.get_errno()
        raise OSError(code, os.strerror(code))
    # This sysctl uses the dispatch pressure mask: normal=1, warning=2, critical=4.
    return level.value


class _PropertyAddress(c.Structure):
    _fields_ = [("selector", c.c_uint32), ("scope", c.c_uint32), ("element", c.c_uint32)]


class Recording:
    def __init__(self):
        audio = _framework("CoreAudio")
        cf = _framework("CoreFoundation")
        address = c.POINTER(_PropertyAddress)
        size = c.POINTER(c.c_uint32)
        args = (c.c_uint32, address, c.c_uint32, c.c_void_p, size)
        self.get_size = _function(audio, "AudioObjectGetPropertyDataSize", c.c_int32, *args)
        self.get_data = _function(audio, "AudioObjectGetPropertyData", c.c_int32, *args, c.c_void_p)
        self.get_string = _function(cf, "CFStringGetCString", c.c_bool,
                                    c.c_void_p, c.c_char_p, c.c_long, c.c_uint32)
        self.release = _function(cf, "CFRelease", None, c.c_void_p)
        self.known_inputs = {}

    def read(self, device, selector, scope=b"glob"):
        address = _PropertyAddress(int.from_bytes(selector, "big"), int.from_bytes(scope, "big"), 0)
        size = c.c_uint32()
        if self.get_size(device, c.byref(address), 0, None, c.byref(size)):
            return None
        values = (c.c_uint32 * (size.value // 4))()
        if size.value and self.get_data(device, c.byref(address), 0, None, c.byref(size), values):
            return None
        return list(values[:size.value // 4])

    def bundle_id(self, process):
        address = _PropertyAddress(int.from_bytes(b"pbid", "big"), int.from_bytes(b"glob", "big"), 0)
        value = c.c_void_p()
        size = c.c_uint32(c.sizeof(value))
        if self.get_data(process, c.byref(address), 0, None, c.byref(size), c.byref(value)) or not value:
            return None
        try:
            name = _string_bytes(self.get_string, value)
            return name.decode() if name is not None else None
        finally:
            self.release(value)

    def active(self):
        processes = self.read(1, b"prs#")  # Hardware system object, current audio clients.
        if processes is None:
            return True  # Wait for Core Audio to recover, including on a service restart.
        self.known_inputs = {pid: route for pid, route in self.known_inputs.items() if pid in processes}
        for process in processes:
            bundle = self.bundle_id(process)
            if bundle in LOGIC_BUNDLE_IDS:
                self.known_inputs.setdefault(process, [])
            elif bundle is not None:
                self.known_inputs.pop(process, None)
            if process not in self.known_inputs:
                continue
            status = self.read(process, b"piri")
            if status == [0]:
                continue
            if status != [1]:
                return True
            devices = self.read(process, b"pdv#", b"inpt")
            if devices:
                self.known_inputs[process] = devices
            devices = devices or self.known_inputs[process] or self.read(1, b"dIn ")
            if not devices or any(self.read(device, b"gone") != [0] for device in devices):
                return True
        return False


def _physical_disk_names(cf, da, disk, release):
    """Include IOMedia ancestors for an eject of the physical APFS store."""
    io = _framework("IOKit")
    ptr, handle = c.c_void_p, c.c_uint32
    make_string = _function(cf, "CFStringCreateWithCString", ptr, ptr, c.c_char_p, c.c_uint32)
    get_string = _function(cf, "CFStringGetCString", c.c_bool, ptr, c.c_char_p, c.c_long, c.c_uint32)
    copy_media = _function(da, "DADiskCopyIOMedia", handle, ptr)
    property_value = _function(io, "IORegistryEntryCreateCFProperty", ptr, handle, ptr, ptr, c.c_uint32)
    parent_entry = _function(io, "IORegistryEntryGetParentEntry", c.c_int32, handle, c.c_char_p, c.POINTER(handle))
    release_media = _function(io, "IOObjectRelease", c.c_int32, handle)
    key = make_string(None, b"BSD Name", UTF8)
    if not key:
        raise RuntimeError("Cannot identify the StudioHub SSD's I/O media.")
    names = set()
    try:
        media = copy_media(disk)
        while media:
            parent = handle()
            try:
                value = property_value(media, key, None, 0)
                if value:
                    try:
                        if name := _string_bytes(get_string, value):
                            names.add(name)
                    finally:
                        release(value)
                if parent_entry(media, b"IOService", c.byref(parent)):
                    break
            finally:
                release_media(media)
            media = parent.value
    finally:
        release(key)
    return names


def _watch_disk(ssd, ready, stop, detached):
    """Run the DA callbacks on one run loop so callback lifetimes match the session."""
    cf = _framework("CoreFoundation")
    da = _framework("DiskArbitration")
    ptr = c.c_void_p
    release = _function(cf, "CFRelease", None, ptr)
    url_from_path = _function(cf, "CFURLCreateFromFileSystemRepresentation", ptr, ptr, c.c_char_p, c.c_long, c.c_bool)
    get_loop = _function(cf, "CFRunLoopGetCurrent", ptr)
    poll = _function(cf, "CFRunLoopRunInMode", c.c_int32, ptr, c.c_double, c.c_bool)
    loop_mode = ptr.in_dll(cf, "kCFRunLoopDefaultMode")
    create_session = _function(da, "DASessionCreate", ptr, ptr)
    from_url = _function(da, "DADiskCreateFromVolumePath", ptr, ptr, ptr, ptr)
    disk_name = _function(da, "DADiskGetBSDName", c.c_char_p, ptr)
    whole_disk = _function(da, "DADiskCopyWholeDisk", ptr, ptr)
    busy = _function(da, "DADissenterCreate", ptr, ptr, c.c_int32, ptr)
    schedule = _function(da, "DASessionScheduleWithRunLoop", None, ptr, ptr, ptr)
    unschedule = _function(da, "DASessionUnscheduleFromRunLoop", None, ptr, ptr, ptr)
    approval = c.CFUNCTYPE(ptr, ptr, ptr)
    notification = c.CFUNCTYPE(None, ptr, ptr)

    mount = ssd.root
    while not mount.is_mount():
        mount = mount.parent
    encoded = os.fsencode(mount)
    with ExitStack() as stack:
        session = create_session(None)
        url = url_from_path(None, encoded, len(encoded), True)
        for ref in (session, url):
            if ref:
                stack.callback(release, ref)
        if not session or not url:
            raise RuntimeError("Disk Arbitration is unavailable.")
        disk = from_url(None, session, url)
        if not disk:
            raise RuntimeError("Disk Arbitration could not resolve the StudioHub SSD.")
        stack.callback(release, disk)
        volume = disk_name(disk)
        if not volume:
            raise RuntimeError("Disk Arbitration did not report a device for the StudioHub SSD.")
        whole = whole_disk(disk)
        names = {volume} | _physical_disk_names(cf, da, disk, release)
        if whole:
            stack.callback(release, whole)
            if name := disk_name(whole):
                names.add(name)

        @approval
        def deny(candidate, _context):
            if disk_name(candidate) in names:
                return busy(None, 0xF8DA0002, None)  # kDAReturnBusy
            return None

        @notification
        def on_detach(candidate, _context):
            if disk_name(candidate) in names:
                detached.set()

        for event in ("Unmount", "Eject"):
            register = _function(da, f"DARegisterDisk{event}ApprovalCallback", None, ptr, ptr, approval, ptr)
            register(session, None, deny, None)
        register_detach = _function(da, "DARegisterDiskDisappearedCallback", None, ptr, ptr, notification, ptr)
        register_detach(session, None, on_detach, None)
        loop = get_loop()
        schedule(session, loop, loop_mode)
        stack.callback(unschedule, session, loop, loop_mode)
        ready.put(None)
        while not stop.is_set():
            if poll(loop_mode, 0.1, False) == 1:  # kCFRunLoopRunFinished
                raise RuntimeError("Disk Arbitration stopped monitoring the StudioHub SSD.")


class Supervisor:
    def __init__(self, ssd, detached, recording):
        self.ssd = ssd
        self.detached = detached
        self.recording = recording

    def check(self):
        if self.detached.is_set():
            raise RuntimeError("The StudioHub SSD disconnected during Suno Rescue.")
        self.ssd.path(".")

    def input_active(self):
        return self.recording is not None and self.recording.active()


@contextmanager
def supervise(ssd):
    detached = threading.Event()
    if os.environ.get("STUDIOHUB_SUPERVISED_WORKER") == "1":
        # StudioMLBridge already manages Disk Arbitration and signals the entire job group.
        yield Supervisor(ssd, detached, None)
        return
    if sys.platform != "darwin":
        raise RuntimeError("Standalone Suno Rescue inference requires macOS.")
    ready = SimpleQueue()
    stop = threading.Event()

    def watch():
        try:
            _watch_disk(ssd, ready, stop, detached)
        except Exception as exc:
            detached.set()
            ready.put(exc)

    thread = threading.Thread(target=watch, name="suno-rescue-disk-arbitration", daemon=True)
    thread.start()
    try:
        try:
            failure = ready.get(timeout=5)
        except Empty as exc:
            raise RuntimeError("Disk Arbitration did not become ready for the StudioHub SSD.") from exc
        if failure is not None:
            raise RuntimeError(f"Cannot start StudioHub SSD supervision: {failure}") from failure
        yield Supervisor(ssd, detached, Recording())
    finally:
        stop.set()
        thread.join(timeout=1)
