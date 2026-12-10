"""The collector: receivers + extensions around the `Engine` (engine.mojo),
and the single-threaded main loop (COL-110..COL-139).

Loop turn: gather fds from every receiver and extension (plus the signal fd),
`poll` with a timeout bounded by the earliest timer (batch timeout, exporter
retry, receiver pacing), let each receiver service its ready fds (network
receivers answer requests inline through the engine), then run timers.
Shutdown order: stop receivers, drain processors in pipeline order (flushing
each into the next), drain exporter queues, flush and shut exporters down, then
extensions."""

from std.ffi import external_call
from std.sys import CompilationTarget

from mojo_otel.collector.batch import Batch
from mojo_otel.collector.config import CollectorConfig, Kind
from mojo_otel.collector.engine import Engine, ExporterSlot, Pipeline
from mojo_otel.collector.auth import is_auth_type, resolve_auth
from mojo_otel.collector.exporters import build_exporter, exp_add_header_lines
from mojo_otel.collector.extensions import (
    ExtensionVariant,
    HealthCheck,
    build_extension,
)
from mojo_otel.collector.processors import build_processor
from mojo_otel.collector.tellog import COLLECTOR_VERSION, kv_i, kv_s
from mojo_otel.collector.receiver_registry import (
    ReceiverVariant,
    attach_receiver_auth,
    build_receiver,
    receiver_single_instance,
    rx_bind,
    rx_complete,
    rx_deadline,
    rx_fds,
    rx_finished,
    rx_service,
    rx_shutdown,
    rx_start,
    rx_tick,
)
from mojo_otel.collector.receivers import Inbound
from mojo_otel.collector.util import mono_ms
from mojo_otel.mem import Buf, peek_int
from mojo_otel.opamp.agent import OpampSettings
from mojo_otel.server.sock import PollFd, poll_fds, ready_events, set_nonblock


def _attach_storage(
    cfg: CollectorConfig, mut slot: ExporterSlot, worker_id: Int, workers: Int
) raises:
    """Resolve `sending_queue.storage: file_storage/<id>` and open the queue."""
    var i = cfg.find(Kind.EXTENSION, slot.storage_id)
    if i < 0 or cfg.extensions[i].type_name != "file_storage":
        raise Error(
            "sending_queue.storage '"
            + slot.storage_id
            + "' is not a file_storage extension"
        )
    var listed = False
    for k in range(len(cfg.service_extensions)):
        if cfg.service_extensions[k] == slot.storage_id:
            listed = True
    if not listed:
        raise Error(
            "storage extension '"
            + slot.storage_id
            + "' is not listed in service.extensions"
        )
    var n = cfg.extensions[i].settings.copy()
    var dir = n.str_("directory")
    if dir == "":
        raise Error("file_storage: 'directory' is required")
    if not n.bool_("create_directory", False):
        var z = List[UInt8](dir.as_bytes())
        z.append(0)
        var ok = external_call["access", Int32](Int(z.unsafe_ptr()), Int32(0)) == 0
        _ = z[0]
        if not ok:
            raise Error(
                "file_storage: directory "
                + dir
                + " does not exist (set create_directory: true)"
            )
    _ = n.dur_ms("timeout", 1000)  # accepted (file lock timeout in the real extension)
    if workers > 1:
        dir += "/worker-" + String(worker_id)
    slot.attach_storage(dir, n.bool_("fsync", False), n.int_("max_bytes", 0), mono_ms())


struct Collector(Movable):
    var receivers: List[ReceiverVariant]
    var extensions: List[ExtensionVariant]
    var engine: Engine
    var started: Bool
    var ran: Bool  # the main loop was entered (start() succeeded)

    def __init__(out self):
        self.receivers = List[ReceiverVariant]()
        self.extensions = List[ExtensionVariant]()
        self.engine = Engine()
        self.started = False
        self.ran = False

    @staticmethod
    def build(
        cfg: CollectorConfig,
        worker_id: Int = 0,
        workers: Int = 1,
        attach_storage: Bool = True,
    ) raises -> Collector:
        """Instantiate every component named in a pipeline (or extension list)
        from a validated config. Raises on bad component settings. In worker
        `worker_id` of `workers` (> 1): single-instance receivers (testdata)
        exist only in worker 0 and health_check is served by the supervisor.
        `attach_storage=False` builds for validation only (no queue files opened)."""
        var c = Collector()
        var rx_index = List[String]()
        var ex_index = List[String]()
        for p in range(len(cfg.pipelines)):
            ref pd = cfg.pipelines[p]
            var pl = Pipeline(pd.id, pd.signal)
            for i in range(len(pd.receivers)):
                var idx = -1
                for k in range(len(rx_index)):
                    if rx_index[k] == pd.receivers[i]:
                        idx = k
                if idx < 0:
                    var d = cfg.receivers[
                        cfg.find(Kind.RECEIVER, pd.receivers[i])
                    ].copy()
                    if worker_id > 0 and receiver_single_instance(d.type_name):
                        continue
                    c.receivers.append(build_receiver(d))
                    attach_receiver_auth(cfg, d, c.receivers[len(c.receivers) - 1])
                    c.engine.rx_stats.append(
                        c.engine.metrics.register(Kind.RECEIVER, d.id)
                    )
                    rx_index.append(d.id)
                    idx = len(rx_index) - 1
                pl.receivers.append(idx)
            for i in range(len(pd.processors)):
                var d = cfg.processors[
                    cfg.find(Kind.PROCESSOR, pd.processors[i])
                ].copy()
                pl.processors.append(build_processor(d))
                pl.proc_stats.append(c.engine.metrics.register(Kind.PROCESSOR, d.id))
                pl.proc_types.append(d.type_name)
            for i in range(len(pd.exporters)):
                var idx = -1
                for k in range(len(ex_index)):
                    if ex_index[k] == pd.exporters[i]:
                        idx = k
                if idx < 0:
                    var d = cfg.exporters[
                        cfg.find(Kind.EXPORTER, pd.exporters[i])
                    ].copy()
                    var st = c.engine.metrics.register(Kind.EXPORTER, d.id)
                    try:
                        var slot = ExporterSlot(d.id, build_exporter(d), d.settings, st)
                        exp_add_header_lines(
                            slot.exp,
                            resolve_auth(
                                cfg, d.settings, "auth", False
                            ).client_headers(),
                        )
                        if slot.storage_id != "" and attach_storage:
                            _attach_storage(cfg, slot, worker_id, workers)
                        c.engine.exporters.append(slot^)
                    except e:
                        raise Error("exporter '" + d.id + "': " + String(e))
                    ex_index.append(d.id)
                    idx = len(ex_index) - 1
                pl.exporters.append(idx)
            c.engine.pipelines.append(pl^)
        for i in range(len(cfg.service_extensions)):
            var d = cfg.extensions[
                cfg.find(Kind.EXTENSION, cfg.service_extensions[i])
            ].copy()
            if d.type_name == "file_storage" or is_auth_type(d.type_name):
                continue  # configuration only: used by sending_queue.storage
            if d.type_name == "opamp":
                # run by the managed loop / supervisor (src/opamp), not a component here
                _ = OpampSettings.from_config(d.settings)
                continue
            if workers > 1 and d.type_name == "health_check":
                continue
            if workers > 1 and worker_id != 0 and d.type_name == "http_forwarder":
                continue  # one ingress listener: worker 0 serves it
            c.extensions.append(build_extension(d))
            _ = c.engine.metrics.register(Kind.EXTENSION, d.id)
        if cfg.tel_logs:
            c.engine.metrics.log.configure(
                cfg.tel_log_level, cfg.tel_log_encoding, cfg.tel_log_outputs
            )
        if cfg.tel_metrics_level > 0 and worker_id == 0 and attach_storage:
            c.extensions.append(
                ExtensionVariant(
                    HealthCheck.metrics(
                        cfg.tel_metrics_host,
                        cfg.tel_metrics_port,
                        cfg.tel_metrics_level,
                    )
                )
            )
        c.engine.metrics.log.info(
            "Configuration loaded",
            [
                kv_i("receivers", len(c.receivers)),
                kv_i("exporters", len(c.engine.exporters)),
                kv_i("pipelines", len(c.engine.pipelines)),
                kv_i("extensions", len(c.extensions)),
            ],
        )
        return c^

    def start(mut self, now: Int) raises:
        """Bind network receivers to the engine, then listen. The collector
        must not be moved after this call (receivers hold the engine address)."""
        var addr = Int(Pointer(to=self.engine))
        for i in range(len(self.receivers)):
            rx_bind(self.receivers[i], addr, i)
        self.engine.metrics.log.info(
            "Starting mojo-otelcol...", [kv_s("Version", COLLECTOR_VERSION)]
        )
        for i in range(len(self.extensions)):
            self.extensions[i][HealthCheck].bind(addr)
            self.extensions[i][HealthCheck].start(now)
            self.engine.metrics.log.info(
                "Starting extension",
                [kv_s("otelcol.component.kind", "extension"), kv_i("index", i)],
            )
        for i in range(len(self.receivers)):
            rx_start(self.receivers[i])
            self.engine.metrics.log.info(
                "Starting receiver",
                [
                    kv_s("otelcol.component.kind", "receiver"),
                    kv_s(
                        "otelcol.component.id",
                        self.engine.metrics.stats[self.engine.rx_stats[i]].id,
                    ),
                ],
            )
        self.engine.metrics.log.info(
            "Everything is ready. Begin running and processing data."
        )
        self.started = True

    # ---- loop ----
    def _handle_inbox(mut self, rx: Int, mut inbox: List[Inbound], now: Int) raises:
        for i in range(len(inbox)):
            var owned = Batch()
            swap(owned, inbox[i].batch)
            var r = self.engine.dispatch(rx, owned^, now)
            rx_complete(self.receivers[rx], inbox[i].token, r[0], r[1])
        inbox.clear()

    def tick(mut self, now: Int) raises:
        self.engine.tick(now)
        for i in range(len(self.receivers)):
            var inbox = List[Inbound]()
            rx_tick(self.receivers[i], now, inbox)
            self._handle_inbox(i, inbox, now)

    def next_deadline(self) -> Int:
        var best = self.engine.next_deadline()
        for i in range(len(self.receivers)):
            var d = rx_deadline(self.receivers[i])
            if d >= 0 and (best < 0 or d < best):
                best = d
        return best

    def all_finished(self) -> Bool:
        for i in range(len(self.receivers)):
            if not rx_finished(self.receivers[i]):
                return False
        return True

    def collect_fds(mut self, mut fds: List[PollFd]):
        for i in range(len(self.receivers)):
            rx_fds(self.receivers[i], fds)
        for i in range(len(self.extensions)):
            self.extensions[i][HealthCheck].fds(fds)

    def service_ready(mut self, fds: List[PollFd]) raises:
        """Let receivers and extensions handle their ready fds, then run timers."""
        var now = mono_ms()
        for i in range(len(self.receivers)):
            var inbox = List[Inbound]()
            rx_service(self.receivers[i], fds, inbox)
            self._handle_inbox(i, inbox, now)
        for i in range(len(self.extensions)):
            self.extensions[i][HealthCheck].service(fds)
        self.tick(mono_ms())

    def poll_once(mut self, timeout_ms: Int, stop_fd: Int) raises -> Bool:
        """One loop turn. Returns True when `stop_fd` is readable."""
        var fds = List[PollFd]()
        if stop_fd >= 0:
            fds.append(PollFd(stop_fd, 1))
        self.collect_fds(fds)
        var stop = False
        if len(fds) == 0:
            if timeout_ms > 0:
                _ = external_call["usleep", Int32](UInt32(timeout_ms * 1000))
        else:
            _ = poll_fds(fds, timeout_ms)
            if stop_fd >= 0 and ready_events(fds, stop_fd) != 0:
                stop = True
        if not stop:
            self.service_ready(fds)
        return stop

    def run(
        mut self,
        stop_fd: Int = -1,
        exit_when_done: Bool = False,
        max_wait_ms: Int = 100,
    ) raises:
        """Main loop until `stop_fd` is readable (signal) or, with
        `exit_when_done`, every finite receiver is exhausted."""
        self.start(mono_ms())
        self.ran = True
        try:
            while True:
                var now = mono_ms()
                var to = max_wait_ms
                var d = self.next_deadline()
                if d >= 0 and d - now < to:
                    to = d - now if d > now else 0
                if self.poll_once(to, stop_fd):
                    break
                if exit_when_done and self.all_finished():
                    self.tick(mono_ms())
                    break
        except e:
            self.shutdown()
            raise e^
        self.shutdown()

    def shutdown(mut self) raises:
        self.engine.metrics.log.info("Starting shutdown...")
        for i in range(len(self.receivers)):
            rx_shutdown(self.receivers[i])
            self.engine.metrics.log.info(
                "Stopped receiver",
                [
                    kv_s("otelcol.component.kind", "receiver"),
                    kv_s(
                        "otelcol.component.id",
                        self.engine.metrics.stats[self.engine.rx_stats[i]].id,
                    ),
                ],
            )
        self.engine.drain_all(mono_ms())
        for i in range(len(self.extensions)):
            self.extensions[i][HealthCheck].shutdown()
        self.engine.metrics.log.info("Shutdown complete.")
        self.started = False


def _stop_handler(sig: Int32):
    """Signal handler: write one byte to fd 250 (the write end of the stop
    socketpair). Mojo has no globals, so the descriptor number is a
    convention instead of a stored flag."""
    var b = UInt8(1)
    _ = external_call["send", Int](Int32(250), Int(Pointer(to=b)), 1, Int32(0))


def open_stop_signalfd() -> Int:
    """Install SIGINT/SIGTERM handlers and return a descriptor that becomes
    readable when either arrives (a socketpair whose write end is fd 250).
    -1 if it cannot be set up. (`signalfd` is not usable: Mojo's runtime
    threads do not block the signals, so the default action would kill us.)"""
    var sv = Buf(8)
    comptime stype = 1 if CompilationTarget.is_macos() else 1 | 2048  # SOCK_NONBLOCK is Linux-only
    if (
        external_call["socketpair", Int32](Int32(1), Int32(stype), Int32(0), sv.addr())
        != 0
    ):
        return -1
    var r = sv.get_i32(0)
    var w = sv.get_i32(4)
    comptime if CompilationTarget.is_macos():
        set_nonblock(r)
        set_nonblock(w)
    if external_call["dup2", Int32](Int32(w), Int32(250)) < 0:
        return -1
    _ = external_call["close", Int32](Int32(w))
    # `sigset` (glibc), not `signal`: src/server declares `signal` with other
    # argument types and one symbol cannot have two declarations in a binary.
    _ = external_call["sigset", Int](Int32(15), _stop_handler)
    _ = external_call["sigset", Int](Int32(2), _stop_handler)
    return r


def _hup_handler(sig: Int32):
    """SIGHUP: write one byte to fd 249 (see `open_hup_fd`)."""
    var b = UInt8(1)
    _ = external_call["send", Int](Int32(249), Int(Pointer(to=b)), 1, Int32(0))


def open_hup_fd() -> Int:
    """Install a SIGHUP handler and return a descriptor that becomes readable
    on each SIGHUP (socketpair whose write end is fd 249). -1 on failure."""
    var sv = Buf(8)
    comptime stype = 1 if CompilationTarget.is_macos() else 1 | 2048  # SOCK_NONBLOCK is Linux-only
    if (
        external_call["socketpair", Int32](Int32(1), Int32(stype), Int32(0), sv.addr())
        != 0
    ):
        return -1
    var r = sv.get_i32(0)
    var w = sv.get_i32(4)
    comptime if CompilationTarget.is_macos():
        set_nonblock(r)
        set_nonblock(w)
    if external_call["dup2", Int32](Int32(w), Int32(249)) < 0:
        _ = external_call["close", Int32](Int32(w))  # SEC-111: no fd leak
        _ = external_call["close", Int32](Int32(r))
        return -1
    _ = external_call["close", Int32](Int32(w))
    _ = external_call["sigset", Int](Int32(1), _hup_handler)
    return r
