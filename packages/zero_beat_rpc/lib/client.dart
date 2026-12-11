/// Loopback / Unix-socket JSON-RPC clients and the libzero loader.
///
/// Import this from the worker isolate. The presentation library stays free of
/// sockets and FFI.
library;

export 'src/client.dart' show RpcClient, NativeCore, openCore;
export 'src/daemon_client.dart'
    show
        DaemonClient,
        DaemonStartFunc,
        daemonSocketPath,
        ensureDaemon,
        probeDaemon,
        resolveDaemonDataDir;
export 'src/ffi_loader.dart' show openLibzero, startZeroNative, stopZeroNative;
